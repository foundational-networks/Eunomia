`timescale 1ns/1ps
// Short directed scenarios for waveform inspection. The receive link is driven
// directly; the sender stays idle.
//
// SCENARIO 0 "growth": one connection, packets 20 and 40 arrive early. The
//   packet driver binds the connection, the engine allocates metadata and grows
//   the bitmap to 48 bits, the gap is filled, the tail merges, and the last
//   packet frees all memory and releases the binding.
// SCENARIO 1 "two_connections": connections 1 and 5 reorder at the same time.
//   With RX_ENGINES = 1 both are bound to engine 0; with RX_ENGINES = 2 they
//   are bound to different engines. Connection 2 stays in order and bypasses.
module tb_quick_scenarios #(parameter int RX_ENGINES = 1, parameter int SCENARIO = 0);
    localparam int CPE = 4;
    localparam int N_CONN = 2 * RX_ENGINES * CPE;
    localparam int CW = $clog2(N_CONN);
    localparam int EW = (RX_ENGINES <= 1) ? 1 : $clog2(RX_ENGINES);
    localparam int BCW = $clog2(CPE + 1);

    bit clk = 0;
    always #2 clk = ~clk;
    bit rst_n = 0;

    logic n_rx_valid = 0, n_rx_last = 0;
    logic [CW-1:0] n_rx_conn = 0;
    logic [31:0] n_rx_psn = 0;
    wire n_rx_ready;
    wire r_valid, r_sack, r_place, r_complete, r_merged, r_extended, r_bypass;
    wire [CW-1:0] r_conn;
    wire [31:0] r_psn, r_head;
    wire [2:0] r_status;
    wire [EW-1:0] r_engine;
    wire dbg_ready;
    wire [10:0] words_used;
    wire [RX_ENGINES*BCW-1:0] bind_count;
    wire [N_CONN-1:0] conn_bound;

    eunomia_core #(.RX_ENGINES(RX_ENGINES), .CONNS_PER_ENGINE(CPE)) dut (
        .clk(clk), .rst_n(rst_n),
        .a_valid(1'b0), .a_ready(), .a_conn('0), .a_data('0), .a_opcode(2'd0), .a_last(1'b0),
        .n_tx_valid(), .n_tx_ready(1'b1), .n_tx_conn(), .n_tx_psn(), .n_tx_data(), .n_tx_opcode(),
        .n_tx_last(), .n_tx_retry(),
        .n_rx_valid(n_rx_valid), .n_rx_ready(n_rx_ready), .n_rx_conn(n_rx_conn), .n_rx_psn(n_rx_psn),
        .n_rx_data({16{n_rx_psn}}), .n_rx_opcode(2'd0), .n_rx_last(n_rx_last),
        .r_valid(r_valid), .r_conn(r_conn), .r_psn(r_psn), .r_status(r_status), .r_head(r_head),
        .r_sack(r_sack), .r_place(r_place), .r_complete(r_complete), .r_merged(r_merged),
        .r_extended(r_extended), .r_bypass(r_bypass), .r_engine(r_engine), .r_data(),
        .mem_rd_en(1'b0), .mem_rd_conn('0), .mem_rd_slot(8'd0), .mem_rd_valid(), .mem_rd_hit(),
        .mem_rd_tag(), .mem_rd_data(),
        .dbg_ready(dbg_ready), .dbg_retry_count(), .dbg_bad_feedback(), .dbg_sack_count(),
        .dbg_words_used(words_used), .dbg_bitmap_blocks(), .dbg_meta_records(),
        .dbg_bind_count(bind_count), .dbg_conn_bound(conn_bound)
    );

    int n_ext = 0, n_merge = 0, n_complete = 0;
    int engine_of [N_CONN];
    always @(posedge clk) if (r_valid) begin
        n_ext += r_extended; n_merge += r_merged; n_complete += r_complete;
        if (!r_bypass) engine_of[r_conn] = r_engine;
        $display("%8t conn %0d psn %3d status %0d head %3d bypass=%b engine=%0d sack=%b extended=%b merged=%b complete=%b words=%0d bound=%b",
                 $time, r_conn, r_psn, r_status, r_head, r_bypass, r_engine, r_sack, r_extended,
                 r_merged, r_complete, words_used, conn_bound);
    end

    task automatic pkt(input int c, input int psn, input bit last = 0);
        @(negedge clk);
        n_rx_valid = 1; n_rx_conn = c; n_rx_psn = psn; n_rx_last = last;
        do @(posedge clk); while (!n_rx_ready);
        @(negedge clk);
        n_rx_valid = 0;
        repeat (40) @(negedge clk);   // leave each packet visible in the waveform
    endtask

    initial begin
        foreach (engine_of[i]) engine_of[i] = -1;
        repeat (4) @(negedge clk);
        rst_n = 1;
        wait (dbg_ready);
        if (SCENARIO == 0) begin
            pkt(1, 20);
            pkt(1, 40);
            for (int p = 0; p < 20; p++) pkt(1, p);
            for (int p = 21; p < 40; p++) pkt(1, p);
            pkt(1, 42, 1);
            pkt(1, 41);
            repeat (400) @(negedge clk);   // garbage collection
            if (n_ext != 2 || n_merge != 1) $fatal(1, "expected 2 extensions and 1 merge, got %0d/%0d", n_ext, n_merge);
            if (n_complete != 1 || words_used != 0 || conn_bound != 0)
                $fatal(1, "expected completion with all memory freed: complete=%0d words=%0d bound=%b", n_complete, words_used, conn_bound);
        end else begin
            pkt(2, 0);
            pkt(1, 3, 1);
            pkt(5, 2, 1);
            pkt(2, 1);
            if ($countones(conn_bound) != 2 || !conn_bound[1] || !conn_bound[5]) $fatal(1, "expected connections 1 and 5 bound: %b", conn_bound);
            if (RX_ENGINES == 1 && (engine_of[1] != 0 || engine_of[5] != 0)) $fatal(1, "expected both on engine 0");
            if (RX_ENGINES > 1 && engine_of[1] == engine_of[5]) $fatal(1, "expected different engines, both on %0d", engine_of[1]);
            for (int p = 0; p < 3; p++) pkt(1, p);
            for (int p = 0; p < 2; p++) pkt(5, p);
            repeat (400) @(negedge clk);   // garbage collection
            if (n_complete != 2 || words_used != 0 || conn_bound != 0)
                $fatal(1, "expected both complete and memory freed: complete=%0d words=%0d bound=%b", n_complete, words_used, conn_bound);
        end
        $display("PASS tb_quick_scenarios scenario=%0d engines=%0d conn1_engine=%0d conn5_engine=%0d",
                 SCENARIO, RX_ENGINES, engine_of[1], engine_of[5]);
        $finish;
    end
endmodule
