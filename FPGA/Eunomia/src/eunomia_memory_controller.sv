`timescale 1ns/1ps
`default_nettype none
// Eunomia memory controller
//
// Storage
//   master_array        POOL_WORDS x 16-bit words, one synchronous block RAM.
//                       Holds per-connection metadata records and bitmap blocks.
//   block_alloc_bitmap  one bit per master_array word, kept as POOL_WORDS/16
//                       16-bit entries in a small distributed RAM.
//   The packet driver supplies the metadata base (HDB_Addr) on each access.
//
// Metadata records grow down from hi_ptr. Bitmap blocks grow up from lo_ptr.
// Each search advances over successive clock cycles.
//
// Metadata record at HDB_Addr (META_WORDS = 3 + MAX_BLOCKS words)
//   +0     {tail_off[7:0], last_off[7:0]}          offsets from the head PSN
//   +1     {head_bm_id, head_bm_index}: 4 bits each, in the low nibble of
//          each byte; the high nibbles hold the 8-bit count of tracked bits
//   +2     {last_valid, 2'b0, circ_blocks[4:0], 3'b0, dyn_blocks[4:0]}
//   +3+k   relative address of bitmap block k: (block address - HDB_Addr)
//          modulo POOL_WORDS
//   The packet driver supplies the expected PSN as the bitmap head.
//
// Operations (one at a time, round-robin between HD bitmap engines)
//   INIT      allocate a metadata record and the first bitmap block, write the
//             default metadata, return HDB_Addr
//   META_RD   return the three management words {+2,+1,+0}
//   META_WR   write the three management words
//   GROW      allocate one bitmap block, clear it, record it as block 'blk'
//   BIT_SET   "set bit 'bit' of block 'blk' of this connection"; returns the
//             previous value of that bit
//   BLK_RD    read the 16-bit bitmap block 'blk'
//   BLK_WR    write the 16-bit bitmap block 'blk'
//   FREE      release 'nblocks' bitmap blocks and the metadata record
//             Allocation flags are cleared. Data is overwritten on reuse.
module eunomia_memory_controller #(
    parameter integer N_REQ = 1,
    parameter integer POOL_WORDS = 1024,
    localparam integer MAX_BLOCKS = 16,
    localparam integer AW = $clog2(POOL_WORDS),
    localparam integer RW = (N_REQ <= 1) ? 1 : $clog2(N_REQ),
    localparam integer META_WORDS = 3 + MAX_BLOCKS,
    localparam integer A_WORDS = POOL_WORDS / 16,
    localparam integer AWW = (A_WORDS <= 1) ? 1 : $clog2(A_WORDS)
)(
    input  wire clk,
    input  wire rst_n,
    // Request channel, one lane per HD bitmap engine
    input  wire [N_REQ-1:0]      req_valid,
    output reg  [N_REQ-1:0]      req_ready,
    input  wire [N_REQ*3-1:0]    req_op,
    input  wire [N_REQ*AW-1:0]   req_hdb,
    input  wire [N_REQ*4-1:0]    req_blk,
    input  wire [N_REQ*4-1:0]    req_bit,
    input  wire [N_REQ*48-1:0]   req_wdata,
    input  wire [N_REQ*5-1:0]    req_nblocks,
    // Response, a one-cycle pulse to the requesting engine
    output reg  [N_REQ-1:0]      rsp_valid,
    output reg  [47:0]           rsp_rdata,
    output reg  [AW-1:0]         rsp_addr,
    output reg                   rsp_bit,
    output reg                   rsp_error,
    // Occupancy counters
    output wire                  ready,
    output reg  [AW:0]           dbg_words_used,
    output reg  [AW:0]           dbg_bitmap_blocks,
    output reg  [AW:0]           dbg_meta_records
);
    localparam [2:0] OP_INIT=3'd0, OP_META_RD=3'd1, OP_META_WR=3'd2, OP_GROW=3'd3,
                     OP_BIT_SET=3'd4, OP_BLK_RD=3'd5, OP_BLK_WR=3'd6, OP_FREE=3'd7;
    localparam [15:0] W2_INIT = {1'b0, 2'b0, 5'd1, 3'b0, 5'd1};
    localparam [AW-1:0] TOP = AW'(POOL_WORDS - 1);
    localparam [AWW-1:0] LAST_AWORD = AWW'(A_WORDS - 1);

    typedef enum logic [4:0] {
        S_CLEAR, S_IDLE, S_BSCAN, S_MSCAN, S_UNDO, S_MMARK, S_IWR, S_GWR,
        S_MRD, S_MWR, S_PTR, S_PTRQ, S_WORDQ, S_FPTR, S_FPTRQ, S_FMETA, S_RESP
    } state_t;
    state_t state;

    // storage
    (* ram_style = "block" *)       reg [15:0] master_array [0:POOL_WORDS-1];
    (* ram_style = "distributed" *) reg [15:0] block_alloc_bitmap [0:A_WORDS-1];

    reg  [AW-1:0]  mem_addr;
    reg            mem_we;
    reg  [15:0]    mem_wdata;
    reg  [15:0]    mem_q;
    always @(posedge clk) begin
        if (mem_we) master_array[mem_addr] <= mem_wdata;
        mem_q <= master_array[mem_addr];
    end

    reg  [AWW-1:0] alloc_addr;
    reg            alloc_we;
    reg  [15:0]    alloc_wdata;
    wire [15:0]    alloc_q = block_alloc_bitmap[alloc_addr];
    always @(posedge clk) if (alloc_we) block_alloc_bitmap[alloc_addr] <= alloc_wdata;

    // registers
    reg [RW-1:0]  owner, rr_next;
    reg [2:0]     op;
    reg [AW-1:0]  hdb, new_blk, abs_addr, scan_b, hi_ptr;
    reg [AWW-1:0] scan_w, lo_ptr;
    reg [3:0]     blk, bitn;
    reg [47:0]    wdata;
    reg [4:0]     nblocks, cnt, run;

    // arbitration
    reg [RW-1:0] selected, first_request;
    reg found_after;
    integer r;
    always @* begin
        selected = '0;
        first_request = '0;
        found_after = 1'b0;
        for (r = N_REQ-1; r >= 0; r = r - 1) begin
            if (req_valid[r]) begin
                first_request = RW'(r);
                if (RW'(r) >= rr_next) begin
                    selected = RW'(r);
                    found_after = 1'b1;
                end
            end
        end
        if (!found_after) selected = first_request;
    end
    wire accept = (state == S_IDLE) && (|req_valid);
    assign ready = (state != S_CLEAR);

    always @* begin
        req_ready = '0;
        rsp_valid = '0;
        if (accept) req_ready[selected] = 1'b1;
        if (state == S_RESP) rsp_valid[owner] = 1'b1;
    end

    // helpers
    function automatic [3:0] first_zero(input [15:0] w);
        integer k;
        begin
            first_zero = 4'd0;
            for (k = 15; k >= 0; k = k - 1)
                if (!w[k]) first_zero = 4'(k);
        end
    endfunction

    wire [3:0]    bscan_bit = first_zero(alloc_q);
    wire [AW-1:0] meta_bit_addr = hdb + AW'(cnt);           // FREE: metadata words
    wire [AW-1:0] ptr_addr = hdb + AW'(3) + AW'(blk);
    wire [AW-1:0] free_ptr_addr = hdb + AW'(3) + AW'(cnt);
    wire [AW-1:0] resolved = hdb + mem_q[AW-1:0];           // HDB_Addr + relative address
    reg  [AW-1:0] base;                                     // metadata record found by INIT
    wire [AW-1:0] rel_init = new_blk - base;                // relative address, modulo POOL_WORDS
    wire [AW-1:0] rel_grow = new_blk - hdb;

    // Port drivers
    always @* begin
        mem_addr = hdb;
        mem_we = 1'b0;
        mem_wdata = 16'd0;
        alloc_addr = '0;
        alloc_we = 1'b0;
        alloc_wdata = 16'd0;
        case (state)
            S_CLEAR: begin
                alloc_addr = scan_w;
                alloc_we = 1'b1;
            end
            S_BSCAN: begin
                alloc_addr = scan_w;
                if (alloc_q != 16'hFFFF) begin
                    alloc_we = 1'b1;
                    alloc_wdata = alloc_q | (16'd1 << bscan_bit);
                end
            end
            S_MSCAN: alloc_addr = scan_b[AW-1:4];
            S_UNDO: begin
                alloc_addr = new_blk[AW-1:4];
                alloc_we = 1'b1;
                alloc_wdata = alloc_q & ~(16'd1 << new_blk[3:0]);
            end
            S_MMARK: begin
                alloc_addr = (base + AW'(cnt)) >> 4;
                alloc_we = 1'b1;
                alloc_wdata = alloc_q | (16'd1 << ((base + AW'(cnt)) & AW'(15)));
            end
            S_IWR: begin
                mem_we = 1'b1;
                case (cnt)
                    5'd0: begin mem_addr = base;            mem_wdata = 16'd0;   end
                    5'd1: begin mem_addr = base + AW'(1);   mem_wdata = 16'd0;   end
                    5'd2: begin mem_addr = base + AW'(2);   mem_wdata = W2_INIT; end
                    5'd3: begin mem_addr = base + AW'(3);   mem_wdata = 16'(rel_init); end
                    default: begin mem_addr = new_blk;      mem_wdata = 16'd0;   end
                endcase
            end
            S_GWR: begin
                mem_we = 1'b1;
                if (cnt == 5'd0) begin
                    mem_addr = ptr_addr;
                    mem_wdata = 16'(rel_grow);
                end else begin
                    mem_addr = new_blk;
                    mem_wdata = 16'd0;
                end
            end
            S_MRD: mem_addr = hdb + AW'(cnt);
            S_MWR: begin
                mem_we = 1'b1;
                mem_addr = hdb + AW'(cnt);
                mem_wdata = wdata[cnt[1:0]*16 +: 16];
            end
            S_PTR: mem_addr = ptr_addr;
            S_PTRQ: begin
                mem_addr = resolved;
                if (op == OP_BLK_WR) begin
                    mem_we = 1'b1;
                    mem_wdata = wdata[15:0];
                end
            end
            S_WORDQ: begin
                mem_addr = abs_addr;
                if (op == OP_BIT_SET) begin
                    mem_we = 1'b1;
                    mem_wdata = mem_q | (16'd1 << bitn);
                end
            end
            S_FPTR: mem_addr = free_ptr_addr;
            S_FPTRQ: begin
                alloc_addr = resolved[AW-1:4];
                alloc_we = 1'b1;
                alloc_wdata = alloc_q & ~(16'd1 << resolved[3:0]);
            end
            S_FMETA: begin
                alloc_addr = meta_bit_addr[AW-1:4];
                alloc_we = 1'b1;
                alloc_wdata = alloc_q & ~(16'd1 << meta_bit_addr[3:0]);
            end
            default: begin end
        endcase
    end

    // state machine
    wire mscan_free = !alloc_q[scan_b[3:0]];
    wire mscan_word_full = (scan_b[3:0] == 4'hF) && (alloc_q == 16'hFFFF);
    wire mscan_word_empty = (scan_b[3:0] == 4'hF) && (alloc_q == 16'h0000) &&
                            ({1'b0, run} + 6'd16 < 6'(META_WORDS));

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_CLEAR;
            owner <= '0;
            rr_next <= '0;
            op <= OP_INIT;
            hdb <= '0;
            new_blk <= '0;
            abs_addr <= '0;
            base <= '0;
            scan_b <= '0;
            scan_w <= '0;
            hi_ptr <= TOP;
            lo_ptr <= '0;
            blk <= '0;
            bitn <= '0;
            wdata <= '0;
            nblocks <= '0;
            cnt <= '0;
            run <= '0;
            rsp_rdata <= '0;
            rsp_addr <= '0;
            rsp_bit <= 1'b0;
            rsp_error <= 1'b0;
            dbg_words_used <= '0;
            dbg_bitmap_blocks <= '0;
            dbg_meta_records <= '0;
        end else begin
            case (state)
                S_CLEAR: begin
                    if (scan_w == LAST_AWORD) state <= S_IDLE;
                    else scan_w <= scan_w + 1'b1;
                end
                S_IDLE: if (accept) begin
                    owner <= selected;
                    rr_next <= (selected == RW'(N_REQ-1)) ? '0 : selected + 1'b1;
                    op <= req_op[selected*3 +: 3];
                    hdb <= req_hdb[selected*AW +: AW];
                    blk <= req_blk[selected*4 +: 4];
                    bitn <= req_bit[selected*4 +: 4];
                    wdata <= req_wdata[selected*48 +: 48];
                    nblocks <= req_nblocks[selected*5 +: 5];
                    rsp_rdata <= '0;
                    rsp_bit <= 1'b0;
                    rsp_error <= 1'b0;
                    cnt <= '0;
                    case (req_op[selected*3 +: 3])
                        OP_INIT, OP_GROW: begin scan_w <= lo_ptr; state <= S_BSCAN; end
                        OP_META_RD: state <= S_MRD;
                        OP_META_WR: state <= S_MWR;
                        OP_FREE: state <= S_FPTR;
                        default: state <= S_PTR;   // BIT_SET, BLK_RD, BLK_WR
                    endcase
                end
                // Left pointer: first free word at or above lo_ptr.
                S_BSCAN: begin
                    if (alloc_q != 16'hFFFF) begin
                        new_blk <= {scan_w, bscan_bit};
                        lo_ptr <= scan_w;
                        dbg_words_used <= dbg_words_used + 1'b1;
                        dbg_bitmap_blocks <= dbg_bitmap_blocks + 1'b1;
                        cnt <= '0;
                        if (op == OP_INIT) begin
                            scan_b <= hi_ptr;
                            run <= '0;
                            state <= S_MSCAN;
                        end else state <= S_GWR;
                    end else if (scan_w == LAST_AWORD) begin
                        rsp_error <= 1'b1;
                        state <= S_RESP;
                    end else scan_w <= scan_w + 1'b1;
                end
                // Right pointer: first run of META_WORDS free words, searching
                // downward from hi_ptr. Whole words that are full are skipped
                // in one step, and empty words are counted in one step.
                S_MSCAN: begin
                    if (mscan_word_full) begin
                        run <= '0;
                        if (scan_b[AW-1:4] == '0) state <= S_UNDO;
                        else scan_b <= scan_b - AW'(16);
                    end else if (mscan_word_empty) begin
                        run <= run + 5'd16;
                        if (scan_b[AW-1:4] == '0) state <= S_UNDO;
                        else scan_b <= scan_b - AW'(16);
                    end else if (mscan_free && run == 5'(META_WORDS-1)) begin
                        base <= scan_b;
                        cnt <= '0;
                        state <= S_MMARK;
                    end else begin
                        run <= mscan_free ? run + 1'b1 : '0;
                        if (scan_b == '0) state <= S_UNDO;
                        else scan_b <= scan_b - 1'b1;
                    end
                end
                S_UNDO: begin
                    dbg_words_used <= dbg_words_used - 1'b1;
                    dbg_bitmap_blocks <= dbg_bitmap_blocks - 1'b1;
                    rsp_error <= 1'b1;
                    state <= S_RESP;
                end
                S_MMARK: begin
                    dbg_words_used <= dbg_words_used + 1'b1;
                    if (cnt == 5'(META_WORDS-1)) begin
                        hi_ptr <= (base == '0) ? '0 : base - 1'b1;
                        dbg_meta_records <= dbg_meta_records + 1'b1;
                        cnt <= '0;
                        state <= S_IWR;
                    end else cnt <= cnt + 1'b1;
                end
                S_IWR: begin
                    if (cnt == 5'd4) begin
                        rsp_addr <= base;
                        state <= S_RESP;
                    end else cnt <= cnt + 1'b1;
                end
                S_GWR: begin
                    if (cnt == 5'd1) begin
                        rsp_addr <= new_blk;
                        state <= S_RESP;
                    end else cnt <= cnt + 1'b1;
                end
                S_MRD: begin
                    if (cnt != 5'd0) rsp_rdata[(cnt[1:0]-2'd1)*16 +: 16] <= mem_q;
                    if (cnt == 5'd3) state <= S_RESP;
                    else cnt <= cnt + 1'b1;
                end
                S_MWR: begin
                    if (cnt == 5'd2) state <= S_RESP;
                    else cnt <= cnt + 1'b1;
                end
                S_PTR: state <= S_PTRQ;
                S_PTRQ: begin
                    abs_addr <= resolved;
                    rsp_addr <= resolved;
                    state <= (op == OP_BLK_WR) ? S_RESP : S_WORDQ;
                end
                S_WORDQ: begin
                    rsp_rdata[15:0] <= mem_q;
                    rsp_bit <= mem_q[bitn];
                    state <= S_RESP;
                end
                S_FPTR: begin
                    if (cnt == nblocks) begin
                        cnt <= '0;
                        state <= S_FMETA;
                    end else state <= S_FPTRQ;
                end
                S_FPTRQ: begin
                    if (resolved[AW-1:4] < lo_ptr) lo_ptr <= resolved[AW-1:4];
                    dbg_words_used <= dbg_words_used - 1'b1;
                    dbg_bitmap_blocks <= dbg_bitmap_blocks - 1'b1;
                    cnt <= cnt + 1'b1;
                    state <= S_FPTR;
                end
                S_FMETA: begin
                    if (meta_bit_addr[AW-1:4] < lo_ptr) lo_ptr <= meta_bit_addr[AW-1:4];
                    dbg_words_used <= dbg_words_used - 1'b1;
                    if (cnt == 5'(META_WORDS-1)) begin
                        // A freed region can join free space anywhere, so the
                        // next metadata search restarts from the top.
                        hi_ptr <= TOP;
                        dbg_meta_records <= dbg_meta_records - 1'b1;
                        state <= S_RESP;
                    end else cnt <= cnt + 1'b1;
                end
                S_RESP: state <= S_IDLE;
                default: state <= S_IDLE;
            endcase
        end
    end

`ifndef SYNTHESIS
    initial begin
        if (POOL_WORDS < 64 || (POOL_WORDS % 16) != 0 || (POOL_WORDS & (POOL_WORDS-1)) != 0)
            $fatal(1, "POOL_WORDS must be a power of two and at least 64");
        if (N_REQ < 1) $fatal(1, "N_REQ must be positive");
    end
`endif
endmodule
`default_nettype wire
