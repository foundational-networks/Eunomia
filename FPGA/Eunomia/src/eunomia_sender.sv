`timescale 1ns/1ps
`default_nettype none
// Simple packet sender with the Eunomia sender-side agent
//
// A general per-connection sender: it assigns PSNs, keeps up to WINDOW
// unacknowledged packets in a block RAM, and retransmits go-back-N from the
// cumulative ACK on a NACK or a timeout.
//
// Sender-side agent behaviour
//   * SACKs for out-of-order packets are consumed here and never trigger
//     loss recovery (only NACKs and timeouts do).
//   * WRITE: the last packet of a WRITE (which carries the application's
//     synchronisation flag) is held until everything before it is
//     acknowledged.
// This is a descriptor-level model: no Ethernet/RoCE framing.
module eunomia_sender #(
    parameter integer N_CONN = 8,
    parameter integer WINDOW = 256,
    parameter integer DATA_W = 512,
    parameter integer RETRY_CYCLES = 1024,
    parameter [31:0] RESET_PSN = 32'd0,
    localparam integer CW = (N_CONN <= 1) ? 1 : $clog2(N_CONN),
    localparam integer SLOT_W = $clog2(WINDOW),
    localparam integer ADDR_W = $clog2(N_CONN * WINDOW),
    localparam integer TIMER_W = $clog2(RETRY_CYCLES + 1)
)(
    input  wire clk,
    input  wire rst_n,
    // Application
    input  wire              a_valid,
    output wire              a_ready,
    input  wire [CW-1:0]     a_conn,
    input  wire [DATA_W-1:0] a_data,
    input  wire [1:0]        a_opcode,     // 0 SEND, 1 WRITE
    input  wire              a_last,
    // Network transmit
    output reg               t_valid,
    input  wire              t_ready,
    output reg  [CW-1:0]     t_conn,
    output reg  [31:0]       t_psn,
    output reg  [DATA_W-1:0] t_data,
    output reg  [1:0]        t_opcode,
    output reg               t_last,
    output reg               t_retry,
    // Feedback from the receiver: ACK / SACK / NACK
    input  wire              f_valid,
    input  wire [CW-1:0]     f_conn,
    input  wire [31:0]       f_ack_next,
    input  wire              f_sack,
    input  wire              f_nack,
    // Debug
    output reg  [31:0]       dbg_retry_count,
    output reg  [31:0]       dbg_bad_feedback,
    output reg  [31:0]       dbg_sack_count,
    output wire [N_CONN-1:0] dbg_pending_write
);
    localparam [1:0] OP_WRITE = 2'd1;
    localparam integer PACK_W = DATA_W + 3;

    reg [31:0] next_psn [0:N_CONN-1];    // next PSN given to the application
    reg [31:0] sent_next [0:N_CONN-1];   // first PSN not yet transmitted
    reg [31:0] base_ack [0:N_CONN-1];    // cumulative ACK
    reg [31:0] hold_psn [0:N_CONN-1];
    reg [N_CONN-1:0] hold_valid, retry_pending;
    reg [TIMER_W-1:0] retry_age [0:N_CONN-1];
    assign dbg_pending_write = hold_valid;

    (* ram_style = "block" *) reg [PACK_W-1:0] retained [0:N_CONN*WINDOW-1];
    reg [PACK_W-1:0] ram_q;
    reg [ADDR_W-1:0] rd_addr;
    reg rd_en;

    // Replay engine (one connection at a time)
    localparam [1:0] R_IDLE=2'd0, R_READ=2'd1, R_EMIT=2'd2;
    reg [1:0]    rstate;
    reg [CW-1:0] rp_conn, rr_conn;
    reg [31:0]   rp_psn, rp_end;
    reg          rp_final;

    wire output_space = !t_valid || t_ready;
    wire emit_replay = (rstate == R_EMIT);
    wire a_conn_ok = (a_conn < N_CONN);
    wire [CW-1:0] ac = a_conn_ok ? a_conn : '0;
    assign a_ready = rst_n && a_conn_ok && output_space && !emit_replay && !hold_valid[ac] &&
                     ((next_psn[ac] - base_ack[ac]) < WINDOW);
    wire app_fire = a_valid && a_ready;
    wire app_hold = (a_opcode == OP_WRITE) && a_last && (base_ack[ac] != next_psn[ac]);

    always @(posedge clk) begin
        if (app_fire)
            retained[ac*WINDOW + next_psn[ac][SLOT_W-1:0]] <= {a_last, a_opcode, a_data};
        if (rd_en) ram_q <= retained[rd_addr];
    end

    // Replay selection
    reg          sel_found, sel_final;
    reg [CW-1:0] sel_conn;
    integer k, i2;
    always @* begin
        sel_found = 1'b0;
        sel_final = 1'b0;
        sel_conn = '0;
        for (k = 0; k < N_CONN; k = k + 1) begin
            i2 = rr_conn + k;
            if (i2 >= N_CONN) i2 = i2 - N_CONN;
            if (!sel_found) begin
                if (hold_valid[i2] && base_ack[i2] == hold_psn[i2]) begin
                    sel_found = 1'b1; sel_final = 1'b1; sel_conn = CW'(i2);
                end else if (retry_pending[i2] && sent_next[i2] != base_ack[i2]) begin
                    sel_found = 1'b1; sel_final = 1'b0; sel_conn = CW'(i2);
                end
            end
        end
    end
    // Skip packets acknowledged while the replay is running.
    wire [31:0] rp_rel = rp_psn - base_ack[rp_conn];
    wire [31:0] eff_psn = rp_rel[31] ? base_ack[rp_conn] : rp_psn;
    wire [31:0] eff_left = rp_end - eff_psn;
    wire        rp_more = (eff_left != 32'd0) && !eff_left[31];
    always @* begin
        rd_en = (rstate == R_READ) && rp_more;
        rd_addr = rp_conn * WINDOW + eff_psn[SLOT_W-1:0];
    end

    // Feedback decode
    wire          f_ok_conn = (f_conn < N_CONN);
    wire [CW-1:0] fc = f_ok_conn ? f_conn : '0;
    wire [31:0]   f_adv = f_ack_next - base_ack[fc];
    wire [31:0]   f_room = sent_next[fc] - f_ack_next;
    wire          f_good = f_valid && f_ok_conn && !f_room[31];

    integer c;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            t_valid <= 1'b0;
            t_conn <= '0; t_psn <= '0; t_data <= '0; t_opcode <= '0; t_last <= 1'b0; t_retry <= 1'b0;
            dbg_retry_count <= '0;
            dbg_bad_feedback <= '0;
            dbg_sack_count <= '0;
            hold_valid <= '0;
            retry_pending <= '0;
            rstate <= R_IDLE;
            rp_conn <= '0; rr_conn <= '0; rp_psn <= '0; rp_end <= '0; rp_final <= 1'b0;
            for (c = 0; c < N_CONN; c = c + 1) begin
                next_psn[c] <= RESET_PSN;
                sent_next[c] <= RESET_PSN;
                base_ack[c] <= RESET_PSN;
                hold_psn[c] <= '0;
                retry_age[c] <= '0;
            end
        end else begin
            // Retransmission timers run while packets are unacknowledged.
            for (c = 0; c < N_CONN; c = c + 1) begin
                if (sent_next[c] == base_ack[c]) begin
                    retry_age[c] <= '0;
                    retry_pending[c] <= 1'b0;
                end
                else if (retry_age[c] == TIMER_W'(RETRY_CYCLES - 1)) begin
                    retry_age[c] <= '0;
                    retry_pending[c] <= 1'b1;
                end else retry_age[c] <= retry_age[c] + 1'b1;
            end

            // Feedback
            if (f_valid) begin
                if (!f_good) dbg_bad_feedback <= dbg_bad_feedback + 1'b1;
                else begin
                    if (!f_adv[31] && f_adv != 32'd0) begin
                        base_ack[fc] <= f_ack_next;
                        retry_age[fc] <= '0;
                    end
                    if (f_sack) dbg_sack_count <= dbg_sack_count + 1'b1;
                    if (f_nack && f_room != 32'd0 && !(rstate != R_IDLE && rp_conn == fc))
                        retry_pending[fc] <= 1'b1;
                end
            end

            // Transmit
            if (output_space) begin
                t_valid <= 1'b0;
                if (emit_replay) begin
                    t_valid <= 1'b1;
                    t_conn <= rp_conn;
                    t_psn <= rp_psn;
                    {t_last, t_opcode, t_data} <= ram_q;
                    t_retry <= !rp_final;
                    if (!rp_final) dbg_retry_count <= dbg_retry_count + 1'b1;
                    if (rp_final) begin
                        hold_valid[rp_conn] <= 1'b0;
                        sent_next[rp_conn] <= rp_psn + 32'd1;
                    end
                end else if (app_fire) begin
                    next_psn[ac] <= next_psn[ac] + 32'd1;
                    if (app_hold) begin
                        hold_valid[ac] <= 1'b1;
                        hold_psn[ac] <= next_psn[ac];
                    end else begin
                        t_valid <= 1'b1;
                        t_conn <= ac;
                        t_psn <= next_psn[ac];
                        t_data <= a_data;
                        t_opcode <= a_opcode;
                        t_last <= a_last;
                        t_retry <= 1'b0;
                        sent_next[ac] <= next_psn[ac] + 32'd1;
                    end
                end
            end

            // Replay engine
            case (rstate)
                R_IDLE: if (sel_found) begin
                    rp_conn <= sel_conn;
                    rr_conn <= (sel_conn == CW'(N_CONN-1)) ? '0 : sel_conn + 1'b1;
                    rp_final <= sel_final;
                    if (sel_final) begin
                        rp_psn <= hold_psn[sel_conn];
                        rp_end <= hold_psn[sel_conn] + 32'd1;
                    end else begin
                        rp_psn <= base_ack[sel_conn];
                        rp_end <= sent_next[sel_conn];
                        retry_pending[sel_conn] <= 1'b0;
                        retry_age[sel_conn] <= '0;
                    end
                    rstate <= R_READ;
                end
                R_READ: begin
                    if (!rp_more) rstate <= R_IDLE;
                    else begin
                        rp_psn <= eff_psn;
                        rstate <= R_EMIT;
                    end
                end
                R_EMIT: if (output_space) begin
                    rp_psn <= rp_psn + 32'd1;
                    rstate <= R_READ;
                end
                default: rstate <= R_IDLE;
            endcase
        end
    end

`ifndef SYNTHESIS
    initial begin
        if (N_CONN < 1 || WINDOW < 2 || WINDOW > 256 || (WINDOW & (WINDOW-1)) != 0 || RETRY_CYCLES < 2)
            $fatal(1, "Invalid sender parameters");
    end
`endif
endmodule
`default_nettype wire
