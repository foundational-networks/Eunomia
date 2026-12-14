`timescale 1ns/1ps
`default_nettype none
// Eunomia hybrid-dynamic (HD) bitmap engine
//
// The engine holds no connection state between packets. For each packet the
// packet driver passes the connection's HDB_Addr and expected PSN (the head).
// The engine fetches the HD bitmap metadata from the memory controller,
// processes the packet and writes the metadata back. Any connection can be
// served by any engine, so the number of connections bound to one engine is
// set only by the packet driver (CONNS_PER_ENGINE).
//
// Bitmap organisation (16-bit blocks, at most 16 blocks = 256 bits)
//   Circular region: blocks 0 .. circ_blocks-1, head at slot
//   head_bm_id*16 + head_bm_index.
//   Linear region: blocks circ_blocks .. dyn_blocks-1. It exists only while a
//   tail is frozen (dyn_blocks > circ_blocks).
//   PSN indexing with delta = psn - head
//     circular: (head_slot + delta) mod circular_size, if delta <= tail - head
//     linear:   circular_size + (psn - tail - 1)
//   bitmap_id = index / 16, bitmap_idx = index % 16.
//   When the head passes the frozen tail, the linear region merges into the
//   circular region (circular_size := dynamic_size).
//
// Responses
//   ACCEPTED  new packet tracked (SACK) or in-order head (cumulative ACK)
//   DUPLICATE already received or older than the head
//   NACK_OOW  cannot be tracked within the 256-bit cap; dropped
//   NO_MEMORY the memory controller has no space; dropped
// When the last packet (Last_Seq) has been delivered in order, the engine
// reports completion. If no packet beyond Last_Seq is tracked, it asks the
// memory controller to free all the connection's memory (garbage collection)
// and returns HDB_Addr = NULL. Otherwise (the next message has already started
// out of order) the bitmap is kept and freed at a later completion.
module eunomia_hd_bitmap #(
    parameter integer POOL_WORDS = 1024,
    parameter integer CW = 3,
    localparam integer AW = $clog2(POOL_WORDS)
)(
    input  wire clk,
    input  wire rst_n,
    // Packet from the packet driver
    input  wire          s_valid,
    output wire          s_ready,
    input  wire [CW-1:0] s_conn,
    input  wire [31:0]   s_psn,
    input  wire [31:0]   s_head,
    input  wire          s_last,
    input  wire          s_hdb_valid,
    input  wire [AW-1:0] s_hdb,
    // Result to the packet driver
    output wire          m_valid,
    input  wire          m_ready,
    output reg  [CW-1:0] m_conn,
    output reg  [2:0]    m_status,
    output reg  [31:0]   m_head,
    output reg           m_sack,
    output reg           m_hdb_valid,
    output reg  [AW-1:0] m_hdb,
    output reg           m_complete,
    output reg           m_merged,
    output reg           m_extended,
    // Memory controller port
    output reg           mc_req_valid,
    input  wire          mc_req_ready,
    output reg  [2:0]    mc_req_op,
    output wire [AW-1:0] mc_req_hdb,
    output reg  [3:0]    mc_req_blk,
    output wire [3:0]    mc_req_bit,
    output reg  [47:0]   mc_req_wdata,
    output wire [4:0]    mc_req_nblocks,
    input  wire          mc_rsp_valid,
    input  wire [47:0]   mc_rsp_rdata,
    input  wire [AW-1:0] mc_rsp_addr,
    input  wire          mc_rsp_bit,
    input  wire          mc_rsp_error,
    output wire          dbg_busy
);
    localparam [2:0] ACCEPTED=3'd0, DUPLICATE=3'd1, NACK_OOW=3'd2, NO_MEMORY=3'd3;
    localparam [2:0] OP_INIT=3'd0, OP_META_RD=3'd1, OP_META_WR=3'd2, OP_GROW=3'd3,
                     OP_BIT_SET=3'd4, OP_BLK_RD=3'd5, OP_BLK_WR=3'd6, OP_FREE=3'd7;

    typedef enum logic [3:0] {
        IDLE, INIT, META_RD, COMPUTE, GROW, BIT_SET, ADV_START, SCAN_RD,
        SCAN_WR, ADV_DONE, FREE, META_WR, RESPOND
    } state_t;
    state_t state;
    reg issued;   // request accepted by the memory controller, waiting for the response

    // Packet
    reg [31:0] psn, head;
    reg [8:0]  delta;          // psn - head, valid when < 256
    reg        last;
    // Per-connection metadata loaded from the shared pool.
    reg [7:0]  tail_off;       // tail - head, valid while a linear region exists
    reg [7:0]  last_off;       // last - head
    reg        last_valid;
    reg [7:0]  head_slot;      // {head_bm_id, head_bm_index}
    reg [4:0]  circ_blocks, dyn_blocks;
    reg [7:0]  pending;        // number of tracked (set) bits
    // Work registers
    reg [3:0]  target_blk, target_bit;
    reg [8:0]  pos;            // slot being scanned during head advance (0..256)
    reg        in_linear;      // scan has passed the frozen tail
    reg [8:0]  circ_left;      // circular positions left up to and including the tail
    reg        scan_end;
    reg [8:0]  advance;
    reg [15:0] scan_word;
    reg        scan_stop;
    reg [8:0]  next_pos, next_circ_left;
    reg        next_in_linear, next_end;

    wire [8:0] circ_bits = {circ_blocks, 4'b0};
    wire [8:0] dyn_bits  = {dyn_blocks, 4'b0};
    wire       tail_valid = dyn_blocks > circ_blocks;
    wire [8:0] remaining = tail_valid ? ({1'b0, tail_off} + 9'd1) : circ_bits;

    assign s_ready = (state == IDLE);
    assign m_valid = (state == RESPOND);
    assign dbg_busy = (state != IDLE);
    assign mc_req_hdb = m_hdb;
    assign mc_req_bit = target_bit;
    assign mc_req_nblocks = dyn_blocks;
    wire mc_done = issued && mc_rsp_valid;

    // index computation
    wire        is_linear = delta >= remaining;
    wire [9:0]  circ_sum = {2'b0, head_slot} + {1'b0, delta};
    wire [9:0]  circ_index = (circ_sum >= {1'b0, circ_bits}) ? circ_sum - {1'b0, circ_bits} : circ_sum;
    wire [9:0]  lin_index = {1'b0, circ_bits} + {1'b0, delta} - {1'b0, remaining};
    wire [9:0]  abs_index = is_linear ? lin_index : circ_index;

    // head-advance helpers
    function automatic [4:0] trailing_ones(input [15:0] w);
        integer k;
        reg stop;
        begin
            trailing_ones = 5'd0;
            stop = 1'b0;
            for (k = 0; k < 16; k = k + 1) begin
                if (!stop && w[k]) trailing_ones = trailing_ones + 5'd1;
                else stop = 1'b1;
            end
        end
    endfunction

    // Number of consecutive logical positions from 'pos' that lie in the same
    // 16-bit block and the same region (the circular region ends at the tail).
    wire [4:0]  word_left = 5'd16 - {1'b0, pos[3:0]};
    wire [4:0]  seg_len = (!in_linear && tail_valid && circ_left < {4'b0, word_left}) ?
                          circ_left[4:0] : word_left;
    wire [15:0] scan_shifted = mc_rsp_rdata[15:0] >> pos[3:0];
    wire [4:0]  ones_raw = trailing_ones(scan_shifted);
    wire [4:0]  ones = (ones_raw < seg_len) ? ones_raw : seg_len;
    wire [16:0] ones_mask = ((17'd1 << ones) - 17'd1) << pos[3:0];
    wire [15:0] cleared_word = mc_rsp_rdata[15:0] & ~ones_mask[15:0];

    // Move 'step' positions forward from (pos, in_linear, circ_left). Steps
    // never cross a block or region boundary, so one wrap check is enough.
    task automatic move(input [8:0] p, input lin, input [8:0] cl, input [4:0] step,
                        output [8:0] p_n, output lin_n, output [8:0] cl_n, output end_n);
        reg [9:0] sum;
        begin
            p_n = p; lin_n = lin; cl_n = cl; end_n = 1'b0;
            sum = {1'b0, p} + {5'b0, step};
            if (lin) begin
                p_n = sum[8:0];
                end_n = (sum[8:0] == dyn_bits);
            end else if (tail_valid && cl == {4'b0, step}) begin
                // Consumed the frozen tail: continue at the first linear slot.
                cl_n = 9'd0;
                lin_n = 1'b1;
                p_n = circ_bits;
            end else begin
                if (tail_valid) cl_n = cl - {4'b0, step};
                p_n = (sum >= {1'b0, circ_bits}) ? sum[8:0] - circ_bits : sum[8:0];
            end
        end
    endtask

    // memory controller requests
    always @* begin
        mc_req_valid = 1'b0;
        mc_req_op = OP_META_RD;
        mc_req_blk = target_blk;
        mc_req_wdata = {{last_valid, 2'b0, circ_blocks, 3'b0, dyn_blocks},
                        {pending[7:4], head_slot[7:4], pending[3:0], head_slot[3:0]},
                        {tail_off, last_off}};
        case (state)
            INIT:     begin mc_req_valid = !issued; mc_req_op = OP_INIT; end
            META_RD:  begin mc_req_valid = !issued; mc_req_op = OP_META_RD; end
            GROW:     begin mc_req_valid = !issued; mc_req_op = OP_GROW; mc_req_blk = dyn_blocks[3:0]; end
            BIT_SET:  begin mc_req_valid = !issued; mc_req_op = OP_BIT_SET; end
            SCAN_RD:  begin mc_req_valid = !issued; mc_req_op = OP_BLK_RD; mc_req_blk = pos[7:4]; end
            SCAN_WR:  begin
                mc_req_valid = !issued;
                mc_req_op = OP_BLK_WR;
                mc_req_blk = pos[7:4];
                mc_req_wdata = {32'd0, scan_word};
            end
            FREE:     begin mc_req_valid = !issued; mc_req_op = OP_FREE; end
            META_WR:  begin mc_req_valid = !issued; mc_req_op = OP_META_WR; end
            default:  begin end
        endcase
    end

    // main FSM
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE;
            issued <= 1'b0;
            psn <= '0; head <= '0; delta <= '0; last <= 1'b0;
            tail_off <= '0; last_off <= '0; last_valid <= 1'b0; head_slot <= '0;
            circ_blocks <= 5'd1; dyn_blocks <= 5'd1; pending <= '0;
            target_blk <= '0; target_bit <= '0;
            pos <= '0; in_linear <= 1'b0; circ_left <= '0; scan_end <= 1'b0;
            advance <= '0; scan_word <= '0; scan_stop <= 1'b0;
            next_pos <= '0; next_circ_left <= '0; next_in_linear <= 1'b0; next_end <= 1'b0;
            m_conn <= '0; m_status <= ACCEPTED; m_head <= '0; m_sack <= 1'b0;
            m_hdb_valid <= 1'b0; m_hdb <= '0; m_complete <= 1'b0;
            m_merged <= 1'b0; m_extended <= 1'b0;
        end else begin
            if (mc_req_valid && mc_req_ready) issued <= 1'b1;
            if (mc_done) issued <= 1'b0;

            case (state)
                IDLE: if (s_valid) begin : accept_packet
                    reg [31:0] d;
                    d = s_psn - s_head;
                    psn <= s_psn;
                    head <= s_head;
                    delta <= d[8:0];
                    last <= s_last;
                    m_conn <= s_conn;
                    m_head <= s_head;
                    m_hdb_valid <= s_hdb_valid;
                    m_hdb <= s_hdb;
                    m_status <= ACCEPTED;
                    m_sack <= 1'b0;
                    m_complete <= 1'b0;
                    m_merged <= 1'b0;
                    m_extended <= 1'b0;
                    advance <= '0;
                    if (d[31]) begin
                        m_status <= DUPLICATE;
                        state <= RESPOND;
                    end else if (d >= 32'd256) begin
                        m_status <= NACK_OOW;
                        state <= RESPOND;
                    end else if (!s_hdb_valid && d == 32'd0) begin
                        // In order with no HD bitmap: nothing to track.
                        m_head <= s_head + 32'd1;
                        m_complete <= s_last;
                        state <= RESPOND;
                    end else if (!s_hdb_valid) begin
                        state <= INIT;          // first out-of-order packet
                    end else begin
                        state <= META_RD;
                    end
                end

                INIT: if (mc_done) begin
                    if (mc_rsp_error) begin
                        m_status <= NO_MEMORY;
                        state <= RESPOND;
                    end else begin
                        m_hdb_valid <= 1'b1;
                        m_hdb <= mc_rsp_addr;
                        tail_off <= '0;
                        last_off <= '0;
                        last_valid <= 1'b0;
                        head_slot <= '0;
                        circ_blocks <= 5'd1;
                        dyn_blocks <= 5'd1;
                        pending <= '0;
                        state <= COMPUTE;
                    end
                end

                META_RD: if (mc_done) begin
                    last_off <= mc_rsp_rdata[7:0];
                    tail_off <= mc_rsp_rdata[15:8];
                    head_slot <= {mc_rsp_rdata[27:24], mc_rsp_rdata[19:16]};   // {head_bm_id, head_bm_index}
                    pending <= {mc_rsp_rdata[31:28], mc_rsp_rdata[23:20]};
                    dyn_blocks <= mc_rsp_rdata[36:32];
                    circ_blocks <= mc_rsp_rdata[44:40];
                    last_valid <= mc_rsp_rdata[47];
                    state <= COMPUTE;
                end

                COMPUTE: begin
                    if (delta == 9'd0) begin
                        if (last) begin last_valid <= 1'b1; last_off <= 8'd0; end
                        state <= ADV_START;
                    end else if (abs_index >= 10'd256) begin
                        m_status <= NACK_OOW;
                        state <= RESPOND;
                    end else begin
                        if (is_linear && !tail_valid) tail_off <= circ_bits[7:0] - 8'd1;
                        target_blk <= abs_index[7:4];
                        target_bit <= abs_index[3:0];
                        state <= ({1'b0, abs_index[7:4]} >= dyn_blocks) ? GROW : BIT_SET;
                    end
                end

                // Append bitmap blocks until the target block exists.
                GROW: if (mc_done) begin
                    if (mc_rsp_error) begin
                        m_status <= NO_MEMORY;
                        state <= META_WR;
                    end else begin
                        dyn_blocks <= dyn_blocks + 5'd1;
                        m_extended <= 1'b1;
                        // dyn_blocks increments at the end of the cycle.
                        if ({1'b0, target_blk} <= dyn_blocks) state <= BIT_SET;
                    end
                end

                BIT_SET: if (mc_done) begin
                    if (mc_rsp_bit) begin
                        m_status <= DUPLICATE;
                        state <= m_extended ? META_WR : RESPOND;
                    end else begin
                        m_sack <= 1'b1;
                        pending <= pending + 8'd1;
                        if (last) begin last_valid <= 1'b1; last_off <= delta[7:0]; end
                        state <= META_WR;
                    end
                end

                // The head packet arrived: consume it, then scan forward for
                // consecutive received packets one block at a time.
                ADV_START: begin : start_advance
                    reg [8:0] p_n, cl_n;
                    reg lin_n, end_n;
                    move({1'b0, head_slot}, 1'b0, remaining, 5'd1, p_n, lin_n, cl_n, end_n);
                    pos <= p_n;
                    in_linear <= lin_n;
                    circ_left <= cl_n;
                    scan_end <= end_n;
                    advance <= 9'd1;
                    state <= end_n ? ADV_DONE : SCAN_RD;
                end

                SCAN_RD: if (mc_done) begin : scan_read
                    reg [8:0] p_n, cl_n;
                    reg lin_n, end_n;
                    scan_word <= cleared_word;
                    if (ones == 5'd0) begin
                        state <= ADV_DONE;
                    end else begin
                        if (ones < seg_len) begin
                            // A hole inside this segment ends the advance.
                            p_n = pos + {4'b0, ones};
                            cl_n = (tail_valid && !in_linear) ? circ_left - {4'b0, ones} : circ_left;
                            lin_n = in_linear;
                            end_n = 1'b0;
                            scan_stop <= 1'b1;
                        end else begin
                            move(pos, in_linear, circ_left, seg_len, p_n, lin_n, cl_n, end_n);
                            scan_stop <= end_n;
                        end
                        next_pos <= p_n;
                        next_in_linear <= lin_n;
                        next_circ_left <= cl_n;
                        next_end <= end_n;
                        advance <= advance + {4'b0, ones};
                        pending <= pending - {3'b0, ones};
                        state <= SCAN_WR;
                    end
                end

                SCAN_WR: if (mc_done) begin
                    pos <= next_pos;
                    in_linear <= next_in_linear;
                    circ_left <= next_circ_left;
                    scan_end <= next_end;
                    state <= scan_stop ? ADV_DONE : SCAN_RD;
                    scan_stop <= 1'b0;
                end

                ADV_DONE: begin
                    m_head <= head + {23'd0, advance};
                    if (in_linear) begin
                        // Merge the linear region after crossing the frozen tail.
                        circ_blocks <= dyn_blocks;
                        head_slot <= (pos == dyn_bits) ? 8'd0 : pos[7:0];
                        m_merged <= 1'b1;
                    end else begin
                        head_slot <= pos[7:0];
                        if (tail_valid) tail_off <= tail_off - advance[7:0];
                    end
                    if (last_valid && {1'b0, last_off} < advance) begin
                        m_complete <= 1'b1;
                        last_valid <= 1'b0;
                        state <= (pending == 8'd0) ? FREE : META_WR;
                    end else begin
                        last_off <= last_off - advance[7:0];
                        state <= META_WR;
                    end
                end

                FREE: if (mc_done) begin
                    m_hdb_valid <= 1'b0;
                    state <= RESPOND;
                end

                META_WR: if (mc_done) state <= RESPOND;

                RESPOND: if (m_ready) state <= IDLE;

                default: state <= IDLE;
            endcase
        end
    end
endmodule
`default_nettype wire
