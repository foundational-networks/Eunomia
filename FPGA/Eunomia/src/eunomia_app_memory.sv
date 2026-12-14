`timescale 1ns/1ps
`default_nettype none
// Application memory model for direct packet placement
//
// Not part of the Eunomia ordering layer. It stands in for host/application
// memory so that tests can check that payloads are placed correctly in any
// arrival order. Each connection owns a ring of SLOTS packet buffers addressed
// by PSN mod SLOTS. A tag RAM records which PSN is stored in each slot; its
// valid bits are cleared by a sweep after reset (ready goes high afterwards).
module eunomia_app_memory #(
    parameter integer N_CONN = 8,
    parameter integer DATA_W = 512,
    parameter integer SLOTS = 256,
    localparam integer CW = (N_CONN <= 1) ? 1 : $clog2(N_CONN),
    localparam integer SW = $clog2(SLOTS),
    localparam integer DEPTH = N_CONN * SLOTS,
    localparam integer AW = $clog2(DEPTH)
)(
    input  wire clk,
    input  wire rst_n,
    output reg  ready,
    input  wire              wr_en,
    input  wire [CW-1:0]     wr_conn,
    input  wire [31:0]       wr_psn,
    input  wire [DATA_W-1:0] wr_data,
    input  wire              rd_en,
    input  wire [CW-1:0]     rd_conn,
    input  wire [SW-1:0]     rd_slot,
    output reg               rd_valid,
    output reg               rd_hit,
    output reg  [31:0]       rd_tag,
    output reg  [DATA_W-1:0] rd_data
);
    (* ram_style = "block" *) reg [DATA_W-1:0] payload [0:DEPTH-1];
    (* ram_style = "block" *) reg [32:0]       tags [0:DEPTH-1];   // {valid, psn}

    reg [AW-1:0] sweep;
    wire wr_ok = ready && wr_en && (wr_conn < N_CONN);
    wire [AW-1:0] wa = AW'(wr_conn) * SLOTS + AW'(wr_psn[SW-1:0]);
    wire [AW-1:0] ra = AW'(rd_conn) * SLOTS + AW'(rd_slot);
    wire tag_we = !ready || wr_ok;
    wire [AW-1:0] tag_wa = ready ? wa : sweep;
    wire [32:0] tag_wd = ready ? {1'b1, wr_psn} : 33'd0;
    reg [32:0] tag_q;

    always @(posedge clk) begin
        if (wr_ok) payload[wa] <= wr_data;
        if (tag_we) tags[tag_wa] <= tag_wd;
        if (rd_en) begin
            rd_data <= payload[ra];
            tag_q <= tags[ra];
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ready <= 1'b0;
            sweep <= '0;
            rd_valid <= 1'b0;
        end else begin
            if (!ready) begin
                if (sweep == AW'(DEPTH - 1)) ready <= 1'b1;
                else sweep <= sweep + 1'b1;
            end
            rd_valid <= rd_en && (rd_conn < N_CONN);
        end
    end

    always @* begin
        rd_hit = tag_q[32];
        rd_tag = tag_q[31:0];
    end
endmodule
`default_nettype wire
