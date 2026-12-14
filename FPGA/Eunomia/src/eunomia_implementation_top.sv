`timescale 1ns/1ps
`default_nettype none
// Board-independent implementation harness (utilization and timing only).
//
// The network model delays or drops some even-ID packets. Odd-ID packets
// stay in order. The observation bit combines data, status and counters.
module eunomia_implementation_top #(
    parameter integer RX_ENGINES = 1,
    parameter integer CONNS_PER_ENGINE = 4,
    parameter integer N_CONN = 2 * RX_ENGINES * CONNS_PER_ENGINE,
    parameter integer DATA_W = 512
)(
    input  wire clk,
    input  wire rst_n,
    output reg  observation_bit
);
    localparam integer CW = (N_CONN <= 1) ? 1 : $clog2(N_CONN);
    localparam integer EW = (RX_ENGINES <= 1) ? 1 : $clog2(RX_ENGINES);
    localparam integer BCW = $clog2(CONNS_PER_ENGINE + 1);

    (* ASYNC_REG = "TRUE" *) reg [1:0] rst_sync;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) rst_sync <= 2'b00;
        else rst_sync <= {rst_sync[0], 1'b1};
    wire rstn = rst_sync[1];

    // xorshift64 pseudo-random source
    reg [63:0] rng;
    always @(posedge clk)
        if (!rstn) rng <= 64'h9E37_79B9_7F4A_7C15;
        else rng <= rng ^ (rng << 13) ^ (rng >> 7) ^ (rng << 17);

    // core
    wire a_ready;
    wire n_tx_valid, n_tx_ready, n_tx_last, n_tx_retry;
    wire [CW-1:0] n_tx_conn;
    wire [31:0] n_tx_psn;
    wire [DATA_W-1:0] n_tx_data;
    wire [1:0] n_tx_opcode;
    reg  o_valid, o_last;
    reg  [CW-1:0] o_conn;
    reg  [31:0] o_psn;
    reg  [DATA_W-1:0] o_data;
    reg  [1:0] o_opcode;
    wire n_rx_ready;
    wire r_valid, r_sack, r_place, r_complete, r_merged, r_extended, r_bypass;
    wire [CW-1:0] r_conn;
    wire [31:0] r_psn, r_head;
    wire [2:0] r_status;
    wire [EW-1:0] r_engine;
    wire [DATA_W-1:0] r_data;
    wire mem_rd_valid, mem_rd_hit;
    wire [31:0] mem_rd_tag;
    wire [DATA_W-1:0] mem_rd_data;
    wire dbg_ready;
    wire [31:0] retries, bad_feedback, sacks;
    wire [10:0] words_used, bitmap_blocks, meta_records;
    wire [RX_ENGINES*BCW-1:0] bind_count;
    wire [N_CONN-1:0] conn_bound;

    (* KEEP_HIERARCHY = "TRUE" *)
    eunomia_core #(.RX_ENGINES(RX_ENGINES), .CONNS_PER_ENGINE(CONNS_PER_ENGINE),
                   .N_CONN(N_CONN), .DATA_W(DATA_W)) core (
        .clk(clk), .rst_n(rstn),
        .a_valid(dbg_ready && rng[3:0] != 4'd0), .a_ready(a_ready), .a_conn(rng[CW+7:8]),
        .a_data({(DATA_W/64){rng}}), .a_opcode(rng[21:20]), .a_last(rng[29:24] == 6'd0),
        .n_tx_valid(n_tx_valid), .n_tx_ready(n_tx_ready), .n_tx_conn(n_tx_conn), .n_tx_psn(n_tx_psn),
        .n_tx_data(n_tx_data), .n_tx_opcode(n_tx_opcode), .n_tx_last(n_tx_last), .n_tx_retry(n_tx_retry),
        .n_rx_valid(o_valid), .n_rx_ready(n_rx_ready), .n_rx_conn(o_conn), .n_rx_psn(o_psn),
        .n_rx_data(o_data), .n_rx_opcode(o_opcode), .n_rx_last(o_last),
        .r_valid(r_valid), .r_conn(r_conn), .r_psn(r_psn), .r_status(r_status), .r_head(r_head),
        .r_sack(r_sack), .r_place(r_place), .r_complete(r_complete), .r_merged(r_merged),
        .r_extended(r_extended), .r_bypass(r_bypass), .r_engine(r_engine), .r_data(r_data),
        .mem_rd_en(rng[40]), .mem_rd_conn(rng[CW+41:42]), .mem_rd_slot(rng[57:50]),
        .mem_rd_valid(mem_rd_valid), .mem_rd_hit(mem_rd_hit), .mem_rd_tag(mem_rd_tag),
        .mem_rd_data(mem_rd_data),
        .dbg_ready(dbg_ready), .dbg_retry_count(retries), .dbg_bad_feedback(bad_feedback),
        .dbg_sack_count(sacks), .dbg_words_used(words_used), .dbg_bitmap_blocks(bitmap_blocks),
        .dbg_meta_records(meta_records), .dbg_bind_count(bind_count), .dbg_conn_bound(conn_bound)
    );

    // network model
    // One delay slot: a packet of an even connection is held for up to 127
    // cycles while later packets overtake it. Drops are rare.
    reg d_valid, d_last;
    reg [CW-1:0] d_conn;
    reg [31:0] d_psn;
    reg [DATA_W-1:0] d_data;
    reg [1:0] d_opcode;
    reg [6:0] d_cnt;
    wire out_free = !o_valid || n_rx_ready;
    wire slot_go = d_valid && d_cnt == 7'd0;
    assign n_tx_ready = out_free && !slot_go;
    wire reorderable = !n_tx_conn[0];

    always @(posedge clk) begin
        if (!rstn) begin
            o_valid <= 1'b0;
            d_valid <= 1'b0;
            d_cnt <= 7'd0;
        end else begin
            if (d_valid && d_cnt != 7'd0) d_cnt <= d_cnt - 7'd1;
            if (out_free) o_valid <= 1'b0;
            if (out_free && slot_go) begin
                o_valid <= 1'b1;
                o_conn <= d_conn; o_psn <= d_psn; o_data <= d_data; o_opcode <= d_opcode; o_last <= d_last;
                d_valid <= 1'b0;
            end else if (n_tx_valid && n_tx_ready) begin
                if (reorderable && !d_valid && rng[35:32] == 4'd0) begin
                    d_valid <= 1'b1;
                    d_cnt <= rng[46:40];
                    d_conn <= n_tx_conn; d_psn <= n_tx_psn; d_data <= n_tx_data;
                    d_opcode <= n_tx_opcode; d_last <= n_tx_last;
                end else if (!(reorderable && rng[63:54] == 10'd0)) begin
                    o_valid <= 1'b1;
                    o_conn <= n_tx_conn; o_psn <= n_tx_psn; o_data <= n_tx_data;
                    o_opcode <= n_tx_opcode; o_last <= n_tx_last;
                end
            end
        end
    end

    // observation
    reg [7:0] fold;
    always @(posedge clk) begin
        fold[0] <= ^{r_valid, r_conn, r_psn, r_status, r_head, r_sack, r_place, r_complete,
                     r_merged, r_extended, r_bypass, r_engine};
        fold[1] <= ^r_data;
        fold[2] <= ^{mem_rd_valid, mem_rd_hit, mem_rd_tag};
        fold[3] <= ^mem_rd_data;
        fold[4] <= ^{retries, bad_feedback, sacks, n_tx_retry, a_ready};
        fold[5] <= ^{words_used, bitmap_blocks, meta_records, bind_count, conn_bound};
        fold[6] <= ^{o_valid, n_rx_ready, d_valid};
        fold[7] <= ^n_tx_data;
        observation_bit <= ^fold;
    end
endmodule
`default_nettype wire
