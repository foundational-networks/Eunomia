`timescale 1ns/1ps
`default_nettype none
// Eunomia packet filter and receiver dispatcher
//
// Per-connection state (all N_CONN connections)
//   expected_psn        first missing PSN (the transport's expected PSN, reused
//                       as the HD bitmap head)
//   hdb_valid/hdb_addr  HDB_Addr, NULL until the connection sees reordering
//   conn_module_valid   connection is bound to an HD bitmap engine
//   conn_to_module_map  which engine
// Per engine: number of bound connections (at most CONNS_PER_ENGINE).
//
// Packet filter
//   bound connection                -> its HD bitmap engine
//   unbound, psn == expected        -> in order: ACK and place directly, no
//                                      engine and no memory controller access
//   unbound, psn <  expected        -> duplicate: ACK, not placed
//   unbound, expected < psn < +256  -> first out-of-order packet: bind the
//                                      connection to an engine with a free slot.
//                                      If every engine is full, NACK (drop), so
//                                      the sender falls back to go-back-N.
//   unbound, psn >= expected + 256  -> NACK (beyond the bitmap cap)
// Every packet produces one response (ACK/SACK/NACK) for the sender-side agent.
// Accepted packets are placed into application memory (m_place) in any order.
//
// Engines work in parallel. Packets of one connection stay in order because a
// connection is served by one engine at a time. The packet waiting at the
// input stage blocks later packets while its engine is busy.
module eunomia_packet_driver #(
    parameter integer N_CONN = 8,
    parameter integer RX_ENGINES = 1,
    parameter integer CONNS_PER_ENGINE = 4,
    parameter integer DATA_W = 512,
    parameter integer AW = 10,
    parameter [31:0] RESET_PSN = 32'd0,
    localparam integer CW = (N_CONN <= 1) ? 1 : $clog2(N_CONN),
    localparam integer EW = (RX_ENGINES <= 1) ? 1 : $clog2(RX_ENGINES),
    localparam integer BCW = $clog2(CONNS_PER_ENGINE + 1)
)(
    input  wire clk,
    input  wire rst_n,
    // Network ingress
    input  wire              s_valid,
    output wire              s_ready,
    input  wire [CW-1:0]     s_conn,
    input  wire [31:0]       s_psn,
    input  wire [DATA_W-1:0] s_data,
    input  wire [1:0]        s_opcode,
    input  wire              s_last,
    // Response: placement + control signal for the sender-side agent
    output reg               m_valid,
    input  wire              m_ready,
    output reg  [CW-1:0]     m_conn,
    output reg  [31:0]       m_psn,
    output reg  [DATA_W-1:0] m_data,
    output reg  [1:0]        m_opcode,
    output reg               m_last,
    output reg  [2:0]        m_status,
    output reg  [31:0]       m_head,       // cumulative ACK: next expected PSN
    output reg               m_sack,       // m_psn received out of order
    output reg               m_place,      // write m_data to application memory
    output reg               m_complete,   // all packets up to Last_Seq received
    output reg               m_merged,
    output reg               m_extended,
    output reg               m_bypass,     // handled by the filter, no engine
    output reg  [EW-1:0]     m_engine,
    // Dispatch to the HD bitmap engines (shared bus, one valid per engine)
    output reg  [RX_ENGINES-1:0] e_s_valid,
    input  wire [RX_ENGINES-1:0] e_s_ready,
    output wire [CW-1:0]     e_s_conn,
    output wire [31:0]       e_s_psn,
    output wire [31:0]       e_s_head,
    output wire              e_s_last,
    output wire              e_s_hdb_valid,
    output wire [AW-1:0]     e_s_hdb,
    // Results from the HD bitmap engines
    input  wire [RX_ENGINES-1:0]      e_m_valid,
    output reg  [RX_ENGINES-1:0]      e_m_ready,
    input  wire [RX_ENGINES*3-1:0]    e_m_status,
    input  wire [RX_ENGINES*32-1:0]   e_m_head,
    input  wire [RX_ENGINES-1:0]      e_m_sack,
    input  wire [RX_ENGINES-1:0]      e_m_hdb_valid,
    input  wire [RX_ENGINES*AW-1:0]   e_m_hdb,
    input  wire [RX_ENGINES-1:0]      e_m_complete,
    input  wire [RX_ENGINES-1:0]      e_m_merged,
    input  wire [RX_ENGINES-1:0]      e_m_extended,
    // Debug
    output wire [RX_ENGINES*BCW-1:0]  dbg_bind_count,
    output wire [N_CONN-1:0]          dbg_conn_bound
);
    localparam [2:0] ACCEPTED=3'd0, DUPLICATE=3'd1, NACK_OOW=3'd2, NO_MEMORY=3'd3,
                     NO_ENGINE=3'd4, BAD_CONN=3'd5;

    // per-connection state
    reg [31:0]   expected_psn [0:N_CONN-1];
    reg          hdb_valid [0:N_CONN-1];
    reg [AW-1:0] hdb_addr [0:N_CONN-1];
    reg          conn_module_valid [0:N_CONN-1];
    reg [EW-1:0] conn_to_module_map [0:N_CONN-1];
    reg [BCW-1:0] bind_count [0:RX_ENGINES-1];

    // per-engine packet buffers
    reg                buf_valid [0:RX_ENGINES-1];
    reg [CW-1:0]       buf_conn [0:RX_ENGINES-1];
    reg [31:0]         buf_psn [0:RX_ENGINES-1];
    reg [DATA_W-1:0]   buf_data [0:RX_ENGINES-1];
    reg [1:0]          buf_opcode [0:RX_ENGINES-1];
    reg                buf_last [0:RX_ENGINES-1];

    // input stage
    reg              st_valid;
    reg [CW-1:0]     st_conn;
    reg [31:0]       st_psn;
    reg [DATA_W-1:0] st_data;
    reg [1:0]        st_opcode;
    reg              st_last;

    genvar gi;
    for (gi = 0; gi < N_CONN; gi = gi + 1) begin : bound_flags
        assign dbg_conn_bound[gi] = conn_module_valid[gi];
    end
    for (gi = 0; gi < RX_ENGINES; gi = gi + 1) begin : count_flags
        assign dbg_bind_count[gi*BCW +: BCW] = bind_count[gi];
    end

    // filter
    wire          st_conn_ok = (st_conn < N_CONN);
    wire [CW-1:0] sc = st_conn_ok ? st_conn : '0;
    wire          st_bound = conn_module_valid[sc];
    wire [EW-1:0] st_eng = conn_to_module_map[sc];
    wire [31:0]   st_expected = expected_psn[sc];
    wire [31:0]   st_delta = st_psn - st_expected;

    // Engine for a new binding: round-robin over engines with a free slot.
    reg [EW-1:0] rr_bind;
    reg          cand_found, any_slot;
    reg [EW-1:0] cand;
    integer e, idx;
    always @* begin
        cand_found = 1'b0;
        any_slot = 1'b0;
        cand = '0;
        for (e = 0; e < RX_ENGINES; e = e + 1) begin
            idx = rr_bind + e;
            if (idx >= RX_ENGINES) idx = idx - RX_ENGINES;
            if (bind_count[idx] < CONNS_PER_ENGINE) begin
                any_slot = 1'b1;
                if (!cand_found && !buf_valid[idx] && e_s_ready[idx]) begin
                    cand_found = 1'b1;
                    cand = EW'(idx);
                end
            end
        end
    end

    localparam [1:0] A_WAIT=2'd0, A_BYPASS=2'd1, A_DISPATCH=2'd2;
    reg [1:0]  action;
    reg [EW-1:0] d_eng;
    reg        d_new_bind;
    reg [2:0]  b_status;
    reg [31:0] b_head;
    reg        b_place, b_complete;
    always @* begin
        action = A_WAIT;
        d_eng = st_eng;
        d_new_bind = 1'b0;
        b_status = ACCEPTED;
        b_head = st_expected;
        b_place = 1'b0;
        b_complete = 1'b0;
        if (!st_conn_ok) begin
            action = A_BYPASS;
            b_status = BAD_CONN;
            b_head = 32'd0;
        end else if (st_bound) begin
            if (!buf_valid[st_eng] && e_s_ready[st_eng]) action = A_DISPATCH;
        end else if (st_delta == 32'd0) begin
            action = A_BYPASS;
            b_head = st_psn + 32'd1;
            b_place = 1'b1;
            b_complete = st_last;
        end else if (st_delta[31]) begin
            action = A_BYPASS;
            b_status = DUPLICATE;
        end else if (st_delta >= 32'd256) begin
            action = A_BYPASS;
            b_status = NACK_OOW;
        end else if (cand_found) begin
            action = A_DISPATCH;
            d_eng = cand;
            d_new_bind = 1'b1;
        end else if (!any_slot) begin
            action = A_BYPASS;
            b_status = NO_ENGINE;
        end
    end

    // response selection
    reg [EW-1:0] rr_resp, r_sel;
    reg          r_found;
    integer e2, idx2;
    always @* begin
        r_found = 1'b0;
        r_sel = '0;
        for (e2 = 0; e2 < RX_ENGINES; e2 = e2 + 1) begin
            idx2 = rr_resp + e2;
            if (idx2 >= RX_ENGINES) idx2 = idx2 - RX_ENGINES;
            if (!r_found && e_m_valid[idx2] && buf_valid[idx2]) begin
                r_found = 1'b1;
                r_sel = EW'(idx2);
            end
        end
    end

    wire response_space = !m_valid || m_ready;
    wire take_engine = response_space && r_found;
    wire take_bypass = response_space && !r_found && st_valid && action == A_BYPASS;
    wire do_dispatch = st_valid && action == A_DISPATCH;
    wire st_consumed = take_bypass || do_dispatch;
    assign s_ready = rst_n && (!st_valid || st_consumed);

    always @* begin
        e_s_valid = '0;
        e_m_ready = '0;
        if (do_dispatch) e_s_valid[d_eng] = 1'b1;
        if (take_engine) e_m_ready[r_sel] = 1'b1;
    end
    assign e_s_conn = sc;
    assign e_s_psn = st_psn;
    assign e_s_head = st_expected;
    assign e_s_last = st_last;
    assign e_s_hdb_valid = hdb_valid[sc];
    assign e_s_hdb = hdb_addr[sc];

    // Engine result fields
    wire [CW-1:0] r_conn = buf_conn[r_sel];
    wire [2:0]    r_status = e_m_status[r_sel*3 +: 3];
    wire          r_release = !e_m_hdb_valid[r_sel];

    integer c;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st_valid <= 1'b0;
            m_valid <= 1'b0;
            rr_bind <= '0;
            rr_resp <= '0;
            for (c = 0; c < N_CONN; c = c + 1) begin
                expected_psn[c] <= RESET_PSN;
                hdb_valid[c] <= 1'b0;
                hdb_addr[c] <= '0;
                conn_module_valid[c] <= 1'b0;
                conn_to_module_map[c] <= '0;
            end
            for (c = 0; c < RX_ENGINES; c = c + 1) begin
                bind_count[c] <= '0;
                buf_valid[c] <= 1'b0;
            end
        end else begin
            // Input stage
            if (s_ready) begin
                st_valid <= s_valid;
                if (s_valid) begin
                    st_conn <= s_conn;
                    st_psn <= s_psn;
                    st_data <= s_data;
                    st_opcode <= s_opcode;
                    st_last <= s_last;
                end
            end

            // Dispatch to an engine
            if (do_dispatch) begin
                buf_valid[d_eng] <= 1'b1;
                buf_conn[d_eng] <= sc;
                buf_psn[d_eng] <= st_psn;
                buf_data[d_eng] <= st_data;
                buf_opcode[d_eng] <= st_opcode;
                buf_last[d_eng] <= st_last;
                if (d_new_bind) begin
                    conn_module_valid[sc] <= 1'b1;
                    conn_to_module_map[sc] <= d_eng;
                    rr_bind <= (d_eng == EW'(RX_ENGINES-1)) ? '0 : d_eng + 1'b1;
                end
            end

            // Binding counters (a bind and a release can coincide)
            for (c = 0; c < RX_ENGINES; c = c + 1) begin
                bind_count[c] <= bind_count[c]
                    + BCW'(do_dispatch && d_new_bind && d_eng == EW'(c))
                    - BCW'(take_engine && r_release && r_sel == EW'(c));
            end

            // Output register
            if (response_space) m_valid <= take_engine || take_bypass;
            if (take_engine) begin
                buf_valid[r_sel] <= 1'b0;
                rr_resp <= (r_sel == EW'(RX_ENGINES-1)) ? '0 : r_sel + 1'b1;
                m_conn <= r_conn;
                m_psn <= buf_psn[r_sel];
                m_data <= buf_data[r_sel];
                m_opcode <= buf_opcode[r_sel];
                m_last <= buf_last[r_sel];
                m_status <= r_status;
                m_head <= e_m_head[r_sel*32 +: 32];
                m_sack <= e_m_sack[r_sel];
                m_place <= (r_status == ACCEPTED);
                m_complete <= e_m_complete[r_sel];
                m_merged <= e_m_merged[r_sel];
                m_extended <= e_m_extended[r_sel];
                m_bypass <= 1'b0;
                m_engine <= r_sel;
                expected_psn[r_conn] <= e_m_head[r_sel*32 +: 32];
                hdb_valid[r_conn] <= e_m_hdb_valid[r_sel];
                hdb_addr[r_conn] <= e_m_hdb[r_sel*AW +: AW];
                if (r_release) conn_module_valid[r_conn] <= 1'b0;
            end else if (take_bypass) begin
                m_conn <= st_conn;
                m_psn <= st_psn;
                m_data <= st_data;
                m_opcode <= st_opcode;
                m_last <= st_last;
                m_status <= b_status;
                m_head <= b_head;
                m_sack <= 1'b0;
                m_place <= b_place;
                m_complete <= b_complete;
                m_merged <= 1'b0;
                m_extended <= 1'b0;
                m_bypass <= 1'b1;
                m_engine <= '0;
                if (b_place) expected_psn[sc] <= b_head;
            end
        end
    end

`ifndef SYNTHESIS
    initial begin
        if (RX_ENGINES < 1 || CONNS_PER_ENGINE < 1 || CONNS_PER_ENGINE > 4)
            $fatal(1, "Expected one or more engines and 1-4 connections per engine");
        if (N_CONN < 1) $fatal(1, "N_CONN must be positive");
    end
`endif
endmodule
`default_nettype wire
