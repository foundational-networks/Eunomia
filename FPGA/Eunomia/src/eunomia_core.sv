`timescale 1ns/1ps
`default_nettype none
// Eunomia core
//
//   sender                   eunomia_sender             sender + sender-side agent
//   packet_driver            eunomia_packet_driver      reordering manager / filter
//   engines[i].hd_bitmap     eunomia_hd_bitmap          RX_ENGINES HD bitmap engines
//   memory_controller        eunomia_memory_controller  shared HD bitmap memory
//   app_memory               eunomia_app_memory         application memory model
//
// Up to RX_ENGINES*CONNS_PER_ENGINE connections can be in reordering at the
// same time, out of N_CONN connections in total. Connections that never
// reorder use only the packet driver's per-connection state (expected PSN and
// HDB_Addr). The network link (n_tx -> n_rx) is external so testbenches can
// drop, reorder and duplicate packets. Responses go to the sender internally.
module eunomia_core #(
    parameter integer RX_ENGINES = 1,
    parameter integer CONNS_PER_ENGINE = 4,
    parameter integer N_CONN = 2 * RX_ENGINES * CONNS_PER_ENGINE,
    parameter integer POOL_WORDS = 1024,
    parameter integer WINDOW = 256,
    parameter integer DATA_W = 512,
    parameter integer RETRY_CYCLES = 1024,
    parameter [31:0] RESET_PSN = 32'd0,
    localparam integer CW = (N_CONN <= 1) ? 1 : $clog2(N_CONN),
    localparam integer EW = (RX_ENGINES <= 1) ? 1 : $clog2(RX_ENGINES),
    localparam integer AW = $clog2(POOL_WORDS),
    localparam integer BCW = $clog2(CONNS_PER_ENGINE + 1)
)(
    input  wire clk,
    input  wire rst_n,
    // Application send interface
    input  wire              a_valid,
    output wire              a_ready,
    input  wire [CW-1:0]     a_conn,
    input  wire [DATA_W-1:0] a_data,
    input  wire [1:0]        a_opcode,
    input  wire              a_last,
    // Network transmit (sender side)
    output wire              n_tx_valid,
    input  wire              n_tx_ready,
    output wire [CW-1:0]     n_tx_conn,
    output wire [31:0]       n_tx_psn,
    output wire [DATA_W-1:0] n_tx_data,
    output wire [1:0]        n_tx_opcode,
    output wire              n_tx_last,
    output wire              n_tx_retry,
    // Network receive (receiver side)
    input  wire              n_rx_valid,
    output wire              n_rx_ready,
    input  wire [CW-1:0]     n_rx_conn,
    input  wire [31:0]       n_rx_psn,
    input  wire [DATA_W-1:0] n_rx_data,
    input  wire [1:0]        n_rx_opcode,
    input  wire              n_rx_last,
    // Receiver responses (observation)
    output wire              r_valid,
    output wire [CW-1:0]     r_conn,
    output wire [31:0]       r_psn,
    output wire [2:0]        r_status,
    output wire [31:0]       r_head,
    output wire              r_sack,
    output wire              r_place,
    output wire              r_complete,
    output wire              r_merged,
    output wire              r_extended,
    output wire              r_bypass,
    output wire [EW-1:0]     r_engine,
    output wire [DATA_W-1:0] r_data,
    // Application memory read port
    input  wire              mem_rd_en,
    input  wire [CW-1:0]     mem_rd_conn,
    input  wire [7:0]        mem_rd_slot,
    output wire              mem_rd_valid,
    output wire              mem_rd_hit,
    output wire [31:0]       mem_rd_tag,
    output wire [DATA_W-1:0] mem_rd_data,
    // Debug
    output wire              dbg_ready,
    output wire [31:0]       dbg_retry_count,
    output wire [31:0]       dbg_bad_feedback,
    output wire [31:0]       dbg_sack_count,
    output wire [AW:0]       dbg_words_used,
    output wire [AW:0]       dbg_bitmap_blocks,
    output wire [AW:0]       dbg_meta_records,
    output wire [RX_ENGINES*BCW-1:0] dbg_bind_count,
    output wire [N_CONN-1:0] dbg_conn_bound
);
    // wiring
    wire mc_ready, mem_ready;
    assign dbg_ready = mc_ready && mem_ready;

    wire              pd_m_valid;
    wire [CW-1:0]     pd_m_conn;
    wire [31:0]       pd_m_psn, pd_m_head;
    wire [DATA_W-1:0] pd_m_data;
    wire [1:0]        pd_m_opcode;
    wire              pd_m_last, pd_m_sack, pd_m_place, pd_m_complete, pd_m_merged, pd_m_extended, pd_m_bypass;
    wire [2:0]        pd_m_status;
    wire [EW-1:0]     pd_m_engine;

    wire [RX_ENGINES-1:0] e_s_valid, e_s_ready, e_m_valid, e_m_ready;
    wire [CW-1:0]  e_s_conn;
    wire [31:0]    e_s_psn, e_s_head;
    wire           e_s_last, e_s_hdb_valid;
    wire [AW-1:0]  e_s_hdb;
    wire [RX_ENGINES*3-1:0]  e_m_status;
    wire [RX_ENGINES*32-1:0] e_m_head;
    wire [RX_ENGINES-1:0]    e_m_sack, e_m_hdb_valid, e_m_complete, e_m_merged, e_m_extended;
    wire [RX_ENGINES*AW-1:0] e_m_hdb;

    wire [RX_ENGINES-1:0]    mc_req_valid, mc_req_ready, mc_rsp_valid;
    wire [RX_ENGINES*3-1:0]  mc_req_op;
    wire [RX_ENGINES*AW-1:0] mc_req_hdb;
    wire [RX_ENGINES*4-1:0]  mc_req_blk, mc_req_bit;
    wire [RX_ENGINES*48-1:0] mc_req_wdata;
    wire [RX_ENGINES*5-1:0]  mc_req_nblocks;
    wire [47:0]   mc_rsp_rdata;
    wire [AW-1:0] mc_rsp_addr;
    wire          mc_rsp_bit, mc_rsp_error;

    // Responses are always consumed (sender feedback and memory are always ready).
    wire pd_m_ready = 1'b1;
    assign r_valid = pd_m_valid;
    assign r_conn = pd_m_conn;
    assign r_psn = pd_m_psn;
    assign r_status = pd_m_status;
    assign r_head = pd_m_head;
    assign r_sack = pd_m_sack;
    assign r_place = pd_m_valid && pd_m_place;
    assign r_complete = pd_m_complete;
    assign r_merged = pd_m_merged;
    assign r_extended = pd_m_extended;
    assign r_bypass = pd_m_bypass;
    assign r_engine = pd_m_engine;
    assign r_data = pd_m_data;

    // sender
    (* KEEP_HIERARCHY = "yes" *)
    eunomia_sender #(.N_CONN(N_CONN), .WINDOW(WINDOW), .DATA_W(DATA_W),
                     .RETRY_CYCLES(RETRY_CYCLES), .RESET_PSN(RESET_PSN)) sender (
        .clk(clk), .rst_n(rst_n),
        .a_valid(a_valid), .a_ready(a_ready), .a_conn(a_conn), .a_data(a_data),
        .a_opcode(a_opcode), .a_last(a_last),
        .t_valid(n_tx_valid), .t_ready(n_tx_ready), .t_conn(n_tx_conn), .t_psn(n_tx_psn),
        .t_data(n_tx_data), .t_opcode(n_tx_opcode), .t_last(n_tx_last), .t_retry(n_tx_retry),
        .f_valid(pd_m_valid), .f_conn(pd_m_conn), .f_ack_next(pd_m_head),
        .f_sack(pd_m_sack), .f_nack(pd_m_status >= 3'd2),
        .dbg_retry_count(dbg_retry_count), .dbg_bad_feedback(dbg_bad_feedback),
        .dbg_sack_count(dbg_sack_count), .dbg_pending_write()
    );

    // packet driver
    wire pd_s_ready;
    assign n_rx_ready = pd_s_ready && dbg_ready;

    (* KEEP_HIERARCHY = "yes" *)
    eunomia_packet_driver #(.N_CONN(N_CONN), .RX_ENGINES(RX_ENGINES),
                            .CONNS_PER_ENGINE(CONNS_PER_ENGINE), .DATA_W(DATA_W),
                            .AW(AW), .RESET_PSN(RESET_PSN)) packet_driver (
        .clk(clk), .rst_n(rst_n),
        .s_valid(n_rx_valid && dbg_ready), .s_ready(pd_s_ready), .s_conn(n_rx_conn),
        .s_psn(n_rx_psn), .s_data(n_rx_data), .s_opcode(n_rx_opcode), .s_last(n_rx_last),
        .m_valid(pd_m_valid), .m_ready(pd_m_ready), .m_conn(pd_m_conn), .m_psn(pd_m_psn),
        .m_data(pd_m_data), .m_opcode(pd_m_opcode), .m_last(pd_m_last),
        .m_status(pd_m_status), .m_head(pd_m_head), .m_sack(pd_m_sack), .m_place(pd_m_place),
        .m_complete(pd_m_complete), .m_merged(pd_m_merged), .m_extended(pd_m_extended),
        .m_bypass(pd_m_bypass), .m_engine(pd_m_engine),
        .e_s_valid(e_s_valid), .e_s_ready(e_s_ready), .e_s_conn(e_s_conn), .e_s_psn(e_s_psn),
        .e_s_head(e_s_head), .e_s_last(e_s_last), .e_s_hdb_valid(e_s_hdb_valid), .e_s_hdb(e_s_hdb),
        .e_m_valid(e_m_valid), .e_m_ready(e_m_ready), .e_m_status(e_m_status), .e_m_head(e_m_head),
        .e_m_sack(e_m_sack), .e_m_hdb_valid(e_m_hdb_valid), .e_m_hdb(e_m_hdb),
        .e_m_complete(e_m_complete), .e_m_merged(e_m_merged), .e_m_extended(e_m_extended),
        .dbg_bind_count(dbg_bind_count), .dbg_conn_bound(dbg_conn_bound)
    );

    // HD bitmap engines
    genvar i;
    for (i = 0; i < RX_ENGINES; i = i + 1) begin : engines
        (* KEEP_HIERARCHY = "yes" *)
        eunomia_hd_bitmap #(.POOL_WORDS(POOL_WORDS), .CW(CW)) hd_bitmap (
            .clk(clk), .rst_n(rst_n),
            .s_valid(e_s_valid[i]), .s_ready(e_s_ready[i]), .s_conn(e_s_conn),
            .s_psn(e_s_psn), .s_head(e_s_head), .s_last(e_s_last),
            .s_hdb_valid(e_s_hdb_valid), .s_hdb(e_s_hdb),
            .m_valid(e_m_valid[i]), .m_ready(e_m_ready[i]), .m_conn(),
            .m_status(e_m_status[i*3 +: 3]), .m_head(e_m_head[i*32 +: 32]),
            .m_sack(e_m_sack[i]), .m_hdb_valid(e_m_hdb_valid[i]), .m_hdb(e_m_hdb[i*AW +: AW]),
            .m_complete(e_m_complete[i]), .m_merged(e_m_merged[i]), .m_extended(e_m_extended[i]),
            .mc_req_valid(mc_req_valid[i]), .mc_req_ready(mc_req_ready[i]),
            .mc_req_op(mc_req_op[i*3 +: 3]), .mc_req_hdb(mc_req_hdb[i*AW +: AW]),
            .mc_req_blk(mc_req_blk[i*4 +: 4]), .mc_req_bit(mc_req_bit[i*4 +: 4]),
            .mc_req_wdata(mc_req_wdata[i*48 +: 48]), .mc_req_nblocks(mc_req_nblocks[i*5 +: 5]),
            .mc_rsp_valid(mc_rsp_valid[i]), .mc_rsp_rdata(mc_rsp_rdata), .mc_rsp_addr(mc_rsp_addr),
            .mc_rsp_bit(mc_rsp_bit), .mc_rsp_error(mc_rsp_error), .dbg_busy()
        );
    end

    // memory controller
    (* KEEP_HIERARCHY = "yes" *)
    eunomia_memory_controller #(.N_REQ(RX_ENGINES), .POOL_WORDS(POOL_WORDS)) memory_controller (
        .clk(clk), .rst_n(rst_n),
        .req_valid(mc_req_valid), .req_ready(mc_req_ready), .req_op(mc_req_op),
        .req_hdb(mc_req_hdb), .req_blk(mc_req_blk), .req_bit(mc_req_bit),
        .req_wdata(mc_req_wdata), .req_nblocks(mc_req_nblocks),
        .rsp_valid(mc_rsp_valid), .rsp_rdata(mc_rsp_rdata), .rsp_addr(mc_rsp_addr),
        .rsp_bit(mc_rsp_bit), .rsp_error(mc_rsp_error), .ready(mc_ready),
        .dbg_words_used(dbg_words_used), .dbg_bitmap_blocks(dbg_bitmap_blocks),
        .dbg_meta_records(dbg_meta_records)
    );

    // application memory
    (* KEEP_HIERARCHY = "yes" *)
    eunomia_app_memory #(.N_CONN(N_CONN), .DATA_W(DATA_W), .SLOTS(256)) app_memory (
        .clk(clk), .rst_n(rst_n), .ready(mem_ready),
        .wr_en(r_place), .wr_conn(pd_m_conn), .wr_psn(pd_m_psn), .wr_data(pd_m_data),
        .rd_en(mem_rd_en), .rd_conn(mem_rd_conn), .rd_slot(mem_rd_slot),
        .rd_valid(mem_rd_valid), .rd_hit(mem_rd_hit), .rd_tag(mem_rd_tag), .rd_data(mem_rd_data)
    );
endmodule
`default_nettype wire
