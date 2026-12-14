`timescale 1ns/1ps
// Memory controller unit test (two requesters).
//  * INIT places the metadata record at the top of the pool and the first
//    bitmap block at the bottom (two-pointer search).
//  * META_RD/WR, GROW, BIT_SET, BLK_RD/WR resolve block numbers through the
//    relative block-address table.
//  * Concurrent requests from two engines are both served.
//  * FREE returns every word; freed space is reused by both pointers.
//  * Exhaustion: INIT and GROW fail cleanly and leave the occupancy unchanged.
module tb_memory_controller #(parameter int POOL_WORDS = 1024);
    localparam int AW = $clog2(POOL_WORDS);
    localparam int META = 19;
    localparam logic [2:0] OP_INIT=0, OP_META_RD=1, OP_META_WR=2, OP_GROW=3,
                           OP_BIT_SET=4, OP_BLK_RD=5, OP_BLK_WR=6, OP_FREE=7;
    localparam logic [15:0] W2_INIT = {1'b0, 2'b0, 5'd1, 3'b0, 5'd1};

    bit clk = 0;
    always #2 clk = ~clk;
    bit rst_n = 0;

    logic [1:0] req_valid = '0;
    wire  [1:0] req_ready, rsp_valid;
    logic [2:0] op [2];
    logic [AW-1:0] hdb [2];
    logic [3:0] blk [2], bitn [2];
    logic [47:0] wd [2];
    logic [4:0] nb [2];
    wire [47:0] rsp_rdata;
    wire [AW-1:0] rsp_addr;
    wire rsp_bit, rsp_error, ready;
    wire [AW:0] used, blocks, metas;

    eunomia_memory_controller #(.N_REQ(2), .POOL_WORDS(POOL_WORDS)) dut (
        .clk(clk), .rst_n(rst_n),
        .req_valid(req_valid), .req_ready(req_ready),
        .req_op({op[1], op[0]}), .req_hdb({hdb[1], hdb[0]}),
        .req_blk({blk[1], blk[0]}), .req_bit({bitn[1], bitn[0]}),
        .req_wdata({wd[1], wd[0]}), .req_nblocks({nb[1], nb[0]}),
        .rsp_valid(rsp_valid), .rsp_rdata(rsp_rdata), .rsp_addr(rsp_addr),
        .rsp_bit(rsp_bit), .rsp_error(rsp_error), .ready(ready),
        .dbg_words_used(used), .dbg_bitmap_blocks(blocks), .dbg_meta_records(metas)
    );

    typedef struct { logic [47:0] rdata; logic [AW-1:0] addr; logic bitv; logic err; } rsp_t;

    task automatic mc(input int r, input logic [2:0] o, input logic [AW-1:0] h,
                      input logic [3:0] b, input logic [3:0] bi, input logic [47:0] w,
                      input logic [4:0] n, output rsp_t rsp);
        @(negedge clk);
        op[r] = o; hdb[r] = h; blk[r] = b; bitn[r] = bi; wd[r] = w; nb[r] = n;
        req_valid[r] = 1'b1;
        do @(posedge clk); while (!req_ready[r]);
        @(negedge clk);
        req_valid[r] = 1'b0;
        do @(posedge clk); while (!rsp_valid[r]);
        rsp.rdata = rsp_rdata; rsp.addr = rsp_addr; rsp.bitv = rsp_bit; rsp.err = rsp_error;
    endtask

    task automatic expect_eq(input string what, input longint got, input longint want);
        if (got !== want) $fatal(1, "%s: got %0d (0x%0h), expected %0d (0x%0h)", what, got, got, want, want);
    endtask

    function automatic logic [AW-1:0] rel(input logic [AW-1:0] a, input logic [AW-1:0] h);
        return a - h;
    endfunction

    rsp_t r0, r1;
    logic [AW-1:0] h0, h1, hx;
    int n_init, n_grow;
    logic [AW-1:0] hlist [$];

    initial begin
        for (int i = 0; i < 2; i++) begin
            op[i] = 0; hdb[i] = 0; blk[i] = 0; bitn[i] = 0; wd[i] = 0; nb[i] = 0;
        end
        repeat (3) @(negedge clk);
        rst_n = 1;
        wait (ready);

        // ---- INIT: metadata at the top, first bitmap block at the bottom
        mc(0, OP_INIT, 0, 0, 0, 0, 0, r0);
        expect_eq("init0 error", r0.err, 0);
        h0 = r0.addr;
        expect_eq("init0 HDB_Addr", h0, POOL_WORDS - META);
        expect_eq("init0 block0 relative address", dut.master_array[h0 + 3], 16'(rel(0, h0)));
        expect_eq("words used", used, META + 1);
        mc(1, OP_INIT, 0, 0, 0, 0, 0, r1);
        h1 = r1.addr;
        expect_eq("init1 HDB_Addr", h1, POOL_WORDS - 2*META);
        expect_eq("init1 block0 relative address", dut.master_array[h1 + 3], 16'(rel(1, h1)));
        expect_eq("meta records", metas, 2);
        expect_eq("bitmap blocks", blocks, 2);

        mc(0, OP_META_RD, h0, 0, 0, 0, 0, r0);
        expect_eq("default metadata", r0.rdata, {W2_INIT, 16'd0, 16'd0});

        // ---- bit and block access through the block table
        mc(0, OP_BIT_SET, h0, 0, 5, 0, 0, r0);
        expect_eq("first set of bit 5", r0.bitv, 0);
        mc(0, OP_BIT_SET, h0, 0, 5, 0, 0, r0);
        expect_eq("second set of bit 5", r0.bitv, 1);
        mc(0, OP_BLK_RD, h0, 0, 0, 0, 0, r0);
        expect_eq("block 0 word", r0.rdata[15:0], 16'h0020);
        mc(0, OP_BLK_WR, h0, 0, 0, 48'h0000_0000_ABCD, 0, r0);
        mc(0, OP_BLK_RD, h0, 0, 0, 0, 0, r0);
        expect_eq("block 0 after write", r0.rdata[15:0], 16'hABCD);
        mc(1, OP_BLK_RD, h1, 0, 0, 0, 0, r1);
        expect_eq("other connection isolated", r1.rdata[15:0], 16'h0000);

        // ---- GROW appends block 1 at the next free bottom word
        mc(0, OP_GROW, h0, 1, 0, 0, 0, r0);
        expect_eq("grow error", r0.err, 0);
        expect_eq("grown block address", r0.addr, 2);
        mc(0, OP_BIT_SET, h0, 1, 15, 0, 0, r0);
        expect_eq("bit in new block", r0.bitv, 0);
        mc(0, OP_BLK_RD, h0, 1, 0, 0, 0, r0);
        expect_eq("new block word", r0.rdata[15:0], 16'h8000);

        // ---- metadata write/read
        mc(0, OP_META_WR, h0, 0, 0, 48'h8102_0305_1122, 0, r0);
        mc(0, OP_META_RD, h0, 0, 0, 0, 0, r0);
        expect_eq("metadata round trip", r0.rdata, 48'h8102_0305_1122);

        // ---- two engines at once
        fork
            mc(0, OP_BIT_SET, h0, 1, 0, 0, 0, r0);
            mc(1, OP_BIT_SET, h1, 0, 3, 0, 0, r1);
        join
        expect_eq("concurrent r0", r0.bitv, 0);
        expect_eq("concurrent r1", r1.bitv, 0);
        mc(1, OP_BLK_RD, h1, 0, 0, 0, 0, r1);
        expect_eq("concurrent r1 word", r1.rdata[15:0], 16'h0008);

        // ---- FREE (garbage collection) and reuse
        mc(0, OP_FREE, h0, 0, 0, 0, 2, r0);
        expect_eq("used after free", used, META + 1);
        expect_eq("records after free", metas, 1);
        mc(0, OP_INIT, 0, 0, 0, 0, 0, r0);
        expect_eq("reinit HDB_Addr reuses the top", r0.addr, POOL_WORDS - META);
        expect_eq("reinit block reuses the bottom", dut.master_array[r0.addr + 3], 16'(rel(0, r0.addr)));
        h0 = r0.addr;
        mc(0, OP_FREE, h0, 0, 0, 0, 1, r0);
        mc(1, OP_FREE, h1, 0, 0, 0, 1, r1);
        expect_eq("pool empty", used, 0);

        // ---- exhaustion
        n_init = 0;
        forever begin
            mc(n_init % 2, OP_INIT, 0, 0, 0, 0, 0, r0);
            if (r0.err) break;
            hlist.push_back(r0.addr);
            n_init++;
        end
        expect_eq("INITs that fit", n_init, POOL_WORDS / (META + 1));
        expect_eq("failed INIT left occupancy unchanged", used, n_init * (META + 1));
        n_grow = 0;
        forever begin
            mc(0, OP_GROW, hlist[0], 4'(1 + n_grow), 0, 0, 0, r0);
            if (r0.err) break;
            n_grow++;
        end
        expect_eq("GROWs that fit", n_grow, POOL_WORDS - n_init * (META + 1));
        expect_eq("pool full", used, POOL_WORDS);
        // Free one connection in the middle; INIT must reuse exactly that space.
        hx = hlist[1];
        mc(1, OP_FREE, hx, 0, 0, 0, 1, r1);
        mc(1, OP_INIT, 0, 0, 0, 0, 0, r1);
        expect_eq("reuse of freed record", r1.addr, hx);
        expect_eq("pool full again", used, POOL_WORDS);
        // Free everything.
        mc(0, OP_FREE, hlist[0], 0, 0, 0, 5'(1 + n_grow), r0);
        for (int i = 1; i < hlist.size(); i++) mc(i % 2, OP_FREE, hlist[i], 0, 0, 0, 1, r0);
        expect_eq("pool empty at end", used, 0);
        expect_eq("no records at end", metas, 0);
        expect_eq("no blocks at end", blocks, 0);

        $display("PASS tb_memory_controller pool=%0d inits=%0d grows=%0d", POOL_WORDS, n_init, n_grow);
        $finish;
    end

    initial begin
        #(POOL_WORDS * 4000);
        $fatal(1, "tb_memory_controller timeout");
    end
endmodule
