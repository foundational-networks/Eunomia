`timescale 1ns/1ps
// End-to-end test: sender -> network model -> Eunomia receiver -> feedback.
//
// Connections 0 .. N_REORDER-1 cross a network that reorders (random delay up
// to MAX_DELAY cycles), drops and duplicates packets. The other connections
// cross a FIFO network and never see reordering. Every connection sends MSGS
// messages of MSG_PKTS packets; odd connections use WRITE (last packet held by
// the sender), even connections use SEND.
//
// Checks
//  * every PSN is placed in application memory with the right payload
//  * the cumulative ACK never moves backwards; every message completes once
//  * in-order connections bypass the bitmap engines
//  * at most CONNS_PER_ENGINE connections are bound to an engine at any time
//  * the sender sees no invalid feedback
//  * at the end every HD bitmap has been garbage-collected (0 words in use),
//    no connection is bound, and the application memory reads back correctly
module tb_eunomia_core #(
    parameter int RX_ENGINES = 1,
    parameter int CONNS_PER_ENGINE = 4,
    parameter int N_CONN = 8,
    parameter int N_REORDER = 4,
    parameter int MSG_PKTS = 256,
    parameter int MSGS = 2,
    parameter int MAX_DELAY = 120,
    parameter int DROP_PER_MILLE = 4,
    parameter int DUP_PER_MILLE = 10,
    parameter int NET_CAP = 48,
    parameter int RETRY_CYCLES = 8192,
    parameter int SEED = 1
);
    localparam int CW = (N_CONN <= 1) ? 1 : $clog2(N_CONN);
    localparam int EW = (RX_ENGINES <= 1) ? 1 : $clog2(RX_ENGINES);
    localparam int BCW = $clog2(CONNS_PER_ENGINE + 1);
    localparam int TOTAL = MSG_PKTS * MSGS;
    localparam logic [2:0] ACCEPTED=0, DUPLICATE=1, NACK_OOW=2, NO_MEMORY=3, NO_ENGINE=4;

    bit clk = 0;
    always #2 clk = ~clk;
    bit rst_n = 0;
    longint cycle = 0;
    always @(posedge clk) cycle++;

    logic a_valid = 0, a_last = 0;
    logic [CW-1:0] a_conn = 0;
    logic [511:0] a_data = 0;
    logic [1:0] a_opcode = 0;
    wire a_ready;
    wire n_tx_valid, n_tx_last, n_tx_retry;
    wire [CW-1:0] n_tx_conn;
    wire [31:0] n_tx_psn;
    wire [511:0] n_tx_data;
    wire [1:0] n_tx_opcode;
    logic n_rx_valid = 0, n_rx_last = 0;
    logic [CW-1:0] n_rx_conn = 0;
    logic [31:0] n_rx_psn = 0;
    logic [511:0] n_rx_data = 0;
    logic [1:0] n_rx_opcode = 0;
    wire n_rx_ready;
    wire r_valid, r_sack, r_place, r_complete, r_merged, r_extended, r_bypass;
    wire [CW-1:0] r_conn;
    wire [31:0] r_psn, r_head;
    wire [2:0] r_status;
    wire [EW-1:0] r_engine;
    wire [511:0] r_data;
    logic mem_rd_en = 0;
    logic [CW-1:0] mem_rd_conn = 0;
    logic [7:0] mem_rd_slot = 0;
    wire mem_rd_valid, mem_rd_hit;
    wire [31:0] mem_rd_tag;
    wire [511:0] mem_rd_data;
    wire dbg_ready;
    wire [31:0] retries, bad_feedback, sacks;
    wire [10:0] words_used, bitmap_blocks, meta_records;
    wire [RX_ENGINES*BCW-1:0] bind_count;
    wire [N_CONN-1:0] conn_bound;
    wire net_ready;

    eunomia_core #(.RX_ENGINES(RX_ENGINES), .CONNS_PER_ENGINE(CONNS_PER_ENGINE), .N_CONN(N_CONN),
                   .RETRY_CYCLES(RETRY_CYCLES)) dut (
        .clk(clk), .rst_n(rst_n),
        .a_valid(a_valid), .a_ready(a_ready), .a_conn(a_conn), .a_data(a_data),
        .a_opcode(a_opcode), .a_last(a_last),
        .n_tx_valid(n_tx_valid), .n_tx_ready(net_ready), .n_tx_conn(n_tx_conn), .n_tx_psn(n_tx_psn),
        .n_tx_data(n_tx_data), .n_tx_opcode(n_tx_opcode), .n_tx_last(n_tx_last), .n_tx_retry(n_tx_retry),
        .n_rx_valid(n_rx_valid), .n_rx_ready(n_rx_ready), .n_rx_conn(n_rx_conn), .n_rx_psn(n_rx_psn),
        .n_rx_data(n_rx_data), .n_rx_opcode(n_rx_opcode), .n_rx_last(n_rx_last),
        .r_valid(r_valid), .r_conn(r_conn), .r_psn(r_psn), .r_status(r_status), .r_head(r_head),
        .r_sack(r_sack), .r_place(r_place), .r_complete(r_complete), .r_merged(r_merged),
        .r_extended(r_extended), .r_bypass(r_bypass), .r_engine(r_engine), .r_data(r_data),
        .mem_rd_en(mem_rd_en), .mem_rd_conn(mem_rd_conn), .mem_rd_slot(mem_rd_slot),
        .mem_rd_valid(mem_rd_valid), .mem_rd_hit(mem_rd_hit), .mem_rd_tag(mem_rd_tag),
        .mem_rd_data(mem_rd_data),
        .dbg_ready(dbg_ready), .dbg_retry_count(retries), .dbg_bad_feedback(bad_feedback),
        .dbg_sack_count(sacks), .dbg_words_used(words_used), .dbg_bitmap_blocks(bitmap_blocks),
        .dbg_meta_records(meta_records), .dbg_bind_count(bind_count), .dbg_conn_bound(conn_bound)
    );

    // Seeded random numbers (portable)
    int unsigned rng_state = SEED;
    function automatic int unsigned rnd(input int unsigned hi);
        rng_state = rng_state * 32'd1664525 + 32'd1013904223;
        return (rng_state >> 8) % (hi + 1);
    endfunction

    function automatic logic [511:0] payload(input int c, input int psn);
        return {16{32'hE0000000 | (c << 20) | psn}};
    endfunction

    // network
    typedef struct {
        logic [CW-1:0] conn; logic [31:0] psn; logic [511:0] data; logic [1:0] opcode;
        logic last; longint due; longint seq;
    } pkt_t;
    pkt_t net [$];
    longint seq_no = 0;
    int dropped = 0, duplicated = 0, delivered_pkts = 0;
    assign net_ready = (net.size() < NET_CAP);

    function automatic bit reordered(input int c);
        return c < N_REORDER;
    endfunction

    always @(posedge clk) if (rst_n && n_tx_valid && net_ready) begin
        pkt_t p;
        p.conn = n_tx_conn; p.psn = n_tx_psn; p.data = n_tx_data;
        p.opcode = n_tx_opcode; p.last = n_tx_last;
        if (reordered(n_tx_conn) && rnd(999) < DROP_PER_MILLE) dropped++;
        else begin
            p.due = cycle + (reordered(n_tx_conn) ? rnd(MAX_DELAY) : 0);
            p.seq = seq_no++;
            net.push_back(p);
            if (reordered(n_tx_conn) && rnd(999) < DUP_PER_MILLE) begin
                p.due = cycle + rnd(MAX_DELAY);
                p.seq = seq_no++;
                net.push_back(p);
                duplicated++;
            end
        end
    end

    int presented = -1;
    always @(negedge clk) if (rst_n) begin
        if (presented < 0) begin
            int best;
            best = -1;
            foreach (net[i])
                if (net[i].due <= cycle &&
                    (best < 0 || net[i].due < net[best].due ||
                     (net[i].due == net[best].due && net[i].seq < net[best].seq)))
                    best = i;
            if (best >= 0) begin
                presented = best;
                n_rx_valid = 1;
                n_rx_conn = net[best].conn; n_rx_psn = net[best].psn; n_rx_data = net[best].data;
                n_rx_opcode = net[best].opcode; n_rx_last = net[best].last;
            end
        end
    end
    always @(posedge clk) if (rst_n && n_rx_valid && n_rx_ready) begin
        net.delete(presented);
        presented = -1;
        n_rx_valid <= 0;
        delivered_pkts++;
    end

    // application
    int app_sent [N_CONN];
    int app_total_sent = 0;
    always @(negedge clk) if (rst_n && dbg_ready) begin
        int c, tries;
        a_valid = 0;
        tries = 0;
        if (app_total_sent < N_CONN * TOTAL) begin
            do begin c = rnd(N_CONN - 1); tries++; end while (app_sent[c] >= TOTAL && tries < 64);
            if (app_sent[c] < TOTAL) begin
                a_valid = 1;
                a_conn = c;
                a_data = payload(c, app_sent[c]);
                a_opcode = (c % 2) ? 2'd1 : 2'd0;
                a_last = (app_sent[c] % MSG_PKTS) == MSG_PKTS - 1;
            end
        end
    end
    always @(posedge clk) if (rst_n && a_valid && a_ready) begin
        app_sent[a_conn]++;
        app_total_sent++;
    end

    // scoreboard
    bit placed [N_CONN][TOTAL];
    int head_seen [N_CONN];
    int completions [N_CONN];
    int n_place = 0, n_dup = 0, n_nack = 0, n_noeng = 0, n_nomem = 0, n_ext = 0, n_merge = 0;
    int n_engine_resp = 0, n_bypass_resp = 0, peak_words = 0, peak_bound = 0;
    int engine_resp [RX_ENGINES];

    always @(posedge clk) if (rst_n) begin
        int nb;
        if (int'(words_used) > peak_words) peak_words = words_used;
        nb = $countones(conn_bound);
        if (nb > peak_bound) peak_bound = nb;
        for (int e = 0; e < RX_ENGINES; e++)
            if (bind_count[e*BCW +: BCW] > CONNS_PER_ENGINE)
                $fatal(1, "engine %0d has %0d bound connections", e, bind_count[e*BCW +: BCW]);
        for (int c = N_REORDER; c < N_CONN; c++)
            if (conn_bound[c]) $fatal(1, "connection %0d never reorders but was bound to an engine", c);
        if (r_valid) begin
            if (r_conn >= N_CONN) $fatal(1, "bad response connection %0d", r_conn);
            if (int'(r_head) < head_seen[r_conn]) $fatal(1, "conn %0d ACK moved back %0d -> %0d", r_conn, head_seen[r_conn], r_head);
            head_seen[r_conn] = r_head;
            if (!reordered(r_conn) && !r_bypass) $fatal(1, "conn %0d (no reordering) used an engine", r_conn);
            if (!reordered(r_conn) && r_status != ACCEPTED && r_status != DUPLICATE)
                $fatal(1, "conn %0d (no reordering) got status %0d", r_conn, r_status);
            if (r_place) begin
                if (r_psn >= TOTAL || r_data !== payload(r_conn, r_psn))
                    $fatal(1, "bad placement conn %0d psn %0d", r_conn, r_psn);
                placed[r_conn][r_psn] = 1;
                n_place++;
            end
            if (r_complete) completions[r_conn]++;
            n_dup += (r_status == DUPLICATE);
            n_nack += (r_status == NACK_OOW);
            n_noeng += (r_status == NO_ENGINE);
            n_nomem += (r_status == NO_MEMORY);
            n_ext += r_extended;
            n_merge += r_merged;
            if (r_bypass) n_bypass_resp++;
            else begin n_engine_resp++; engine_resp[r_engine]++; end
        end
    end

    function automatic bit all_done();
        for (int c = 0; c < N_CONN; c++)
            if (head_seen[c] != TOTAL || completions[c] < MSGS) return 0;
        return 1;
    endfunction

    initial begin
        foreach (app_sent[c]) begin app_sent[c] = 0; head_seen[c] = 0; completions[c] = 0; end
        foreach (engine_resp[e]) engine_resp[e] = 0;
        repeat (4) @(negedge clk);
        rst_n = 1;
        wait (dbg_ready);
        while (!all_done()) repeat (64) @(negedge clk);
        repeat (20) @(negedge clk);

        for (int c = 0; c < N_CONN; c++) begin
            if (completions[c] != MSGS) $fatal(1, "conn %0d completed %0d messages, expected %0d", c, completions[c], MSGS);
            for (int p = 0; p < TOTAL; p++)
                if (!placed[c][p]) $fatal(1, "conn %0d psn %0d never placed", c, p);
        end
        if (bad_feedback != 0) $fatal(1, "sender rejected %0d feedback messages", bad_feedback);
        if (words_used != 0 || meta_records != 0 || bitmap_blocks != 0)
            $fatal(1, "memory not garbage-collected: words=%0d records=%0d blocks=%0d", words_used, meta_records, bitmap_blocks);
        if (conn_bound != 0) $fatal(1, "connections still bound: %b", conn_bound);
        if (N_REORDER > 0 && (n_engine_resp == 0 || n_ext == 0 || peak_words == 0))
            $fatal(1, "coverage: engine responses %0d, extensions %0d, peak words %0d", n_engine_resp, n_ext, peak_words);
        if (N_REORDER > RX_ENGINES * CONNS_PER_ENGINE && n_noeng == 0)
            $fatal(1, "coverage: engine capacity was never exceeded");

        // Application memory read-back: the last 256 PSNs of every connection.
        for (int c = 0; c < N_CONN; c++) begin
            for (int s = 0; s < 256; s++) begin
                int want;
                want = TOTAL - 256 + ((s - (TOTAL - 256)) % 256 + 256) % 256;
                @(negedge clk);
                mem_rd_en = 1; mem_rd_conn = c; mem_rd_slot = s;
                @(negedge clk);
                mem_rd_en = 0;
                if (!mem_rd_hit || mem_rd_tag != want || mem_rd_data !== payload(c, want))
                    $fatal(1, "memory read-back conn %0d slot %0d: hit %b tag %0d, expected %0d", c, s, mem_rd_hit, mem_rd_tag, want);
            end
        end

        $display("STATS cycles=%0d delivered=%0d dropped=%0d duplicated=%0d retries=%0d sacks=%0d",
                 cycle, delivered_pkts, dropped, duplicated, retries, sacks);
        $display("STATS bypass=%0d engine=%0d dup=%0d nack=%0d no_engine=%0d no_memory=%0d extended=%0d merged=%0d peak_words=%0d peak_bound=%0d",
                 n_bypass_resp, n_engine_resp, n_dup, n_nack, n_noeng, n_nomem, n_ext, n_merge, peak_words, peak_bound);
        for (int e = 0; e < RX_ENGINES; e++) $display("STATS engine %0d responses=%0d", e, engine_resp[e]);
        $display("PASS tb_eunomia_core engines=%0d conns=%0d reordered=%0d packets=%0d", RX_ENGINES, N_CONN, N_REORDER, N_CONN * TOTAL);
        $finish;
    end

    initial begin
        #(64'd400_000_000);
        for (int c = 0; c < N_CONN; c++)
            $display("conn %0d: app_sent=%0d acked_head=%0d completions=%0d bound=%b sender_base=%0d sent_next=%0d",
                     c, app_sent[c], head_seen[c], completions[c], conn_bound[c],
                     dut.sender.base_ack[c], dut.sender.sent_next[c]);
        $display("network queue=%0d words_used=%0d retries=%0d", net.size(), words_used, retries);
        $fatal(1, "tb_eunomia_core timeout: app_sent=%0d", app_total_sent);
    end
endmodule
