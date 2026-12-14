`timescale 1ns/1ps
// HD bitmap engine + memory controller test.
//
// The testbench supplies the expected PSN and metadata address for each flow.
// A reference model tracks received PSNs independently of physical slots.
//
// POOL_WORDS >= 128: directed growth/merge/GC scenario, then a random test
//                    with four interleaved connections on one engine.
// POOL_WORDS <  128: memory exhaustion (NO_MEMORY) and recovery after GC.
module tb_hd_bitmap #(parameter int POOL_WORDS = 1024, parameter int SEED = 7,
                      parameter int MSG_PKTS = 700, parameter int ROUNDS = 2);
    localparam int AW = $clog2(POOL_WORDS);
    localparam int NC = 4;
    localparam logic [2:0] ACCEPTED=0, DUPLICATE=1, NACK_OOW=2, NO_MEMORY=3;

    bit clk = 0;
    always #2 clk = ~clk;
    bit rst_n = 0;

    logic s_valid = 0, s_last = 0, s_hdb_valid = 0;
    logic [1:0] s_conn = 0;
    logic [31:0] s_psn = 0, s_head = 0;
    logic [AW-1:0] s_hdb = 0;
    wire s_ready, m_valid;
    wire [1:0] m_conn;
    wire [2:0] m_status;
    wire [31:0] m_head;
    wire m_sack, m_hdb_valid, m_complete, m_merged, m_extended;
    wire [AW-1:0] m_hdb;
    wire mc_req_valid, mc_req_ready, mc_rsp_valid, mc_rsp_bit, mc_rsp_error, mc_ready;
    wire [2:0] mc_req_op;
    wire [AW-1:0] mc_req_hdb, mc_rsp_addr;
    wire [3:0] mc_req_blk, mc_req_bit;
    wire [47:0] mc_req_wdata, mc_rsp_rdata;
    wire [4:0] mc_req_nblocks;
    wire [AW:0] used, blocks, metas;

    eunomia_hd_bitmap #(.POOL_WORDS(POOL_WORDS), .CW(2)) dut (
        .clk(clk), .rst_n(rst_n),
        .s_valid(s_valid), .s_ready(s_ready), .s_conn(s_conn), .s_psn(s_psn), .s_head(s_head),
        .s_last(s_last), .s_hdb_valid(s_hdb_valid), .s_hdb(s_hdb),
        .m_valid(m_valid), .m_ready(1'b1), .m_conn(m_conn), .m_status(m_status), .m_head(m_head),
        .m_sack(m_sack), .m_hdb_valid(m_hdb_valid), .m_hdb(m_hdb), .m_complete(m_complete),
        .m_merged(m_merged), .m_extended(m_extended),
        .mc_req_valid(mc_req_valid), .mc_req_ready(mc_req_ready), .mc_req_op(mc_req_op),
        .mc_req_hdb(mc_req_hdb), .mc_req_blk(mc_req_blk), .mc_req_bit(mc_req_bit),
        .mc_req_wdata(mc_req_wdata), .mc_req_nblocks(mc_req_nblocks),
        .mc_rsp_valid(mc_rsp_valid), .mc_rsp_rdata(mc_rsp_rdata), .mc_rsp_addr(mc_rsp_addr),
        .mc_rsp_bit(mc_rsp_bit), .mc_rsp_error(mc_rsp_error), .dbg_busy()
    );
    eunomia_memory_controller #(.N_REQ(1), .POOL_WORDS(POOL_WORDS)) mc (
        .clk(clk), .rst_n(rst_n),
        .req_valid(mc_req_valid), .req_ready(mc_req_ready), .req_op(mc_req_op),
        .req_hdb(mc_req_hdb), .req_blk(mc_req_blk), .req_bit(mc_req_bit),
        .req_wdata(mc_req_wdata), .req_nblocks(mc_req_nblocks),
        .rsp_valid(mc_rsp_valid), .rsp_rdata(mc_rsp_rdata), .rsp_addr(mc_rsp_addr),
        .rsp_bit(mc_rsp_bit), .rsp_error(mc_rsp_error), .ready(mc_ready),
        .dbg_words_used(used), .dbg_bitmap_blocks(blocks), .dbg_meta_records(metas)
    );

    // reference model
    typedef struct {
        logic [2:0] status; int unsigned head; bit sack, merged, extended, complete, hdb_valid;
    } result_t;

    class hd_model;
        int unsigned head;
        bit hdb_valid, tail_valid, last_valid;
        int circ, dyn;
        int unsigned tail, last_psn;
        bit got [int unsigned];

        function new(); reset_conn(); endfunction
        function void reset_conn();
            hdb_valid = 0; tail_valid = 0; last_valid = 0; circ = 16; dyn = 16; got.delete();
        endfunction

        function result_t process(int unsigned psn, bit last);
            result_t r;
            int delta, remaining, idx, need;
            r = '{ACCEPTED, head, 0, 0, 0, 0, hdb_valid};
            delta = int'(psn - head);
            if (delta < 0) begin r.status = DUPLICATE; return r; end
            if (delta >= 256) begin r.status = NACK_OOW; return r; end
            if (!hdb_valid && delta == 0) begin
                head++; r.head = head; r.complete = last; return r;
            end
            if (!hdb_valid) begin
                hdb_valid = 1; circ = 16; dyn = 16; tail_valid = 0; last_valid = 0; got.delete();
                r.hdb_valid = 1;
            end
            if (delta == 0) begin
                if (last) begin last_valid = 1; last_psn = psn; end
                head++;
                while (got.exists(head)) begin got.delete(head); head++; end
                if (tail_valid && int'(head - tail) > 0) begin
                    circ = dyn; tail_valid = 0; r.merged = 1;
                end
                r.head = head;
                if (last_valid && int'(head - last_psn) > 0) begin
                    // Completion. Free the bitmap only if nothing beyond
                    // Last_Seq is tracked (the next message may have started).
                    r.complete = 1;
                    last_valid = 0;
                    if (got.size() == 0) begin reset_conn(); r.hdb_valid = 0; end
                end
                return r;
            end
            remaining = tail_valid ? int'(tail - head) + 1 : circ;
            if (delta >= remaining) begin
                idx = circ + delta - remaining;
                if (idx >= 256) begin r.status = NACK_OOW; return r; end
                need = (idx / 16 + 1) * 16;
                if (got.exists(psn)) begin r.status = DUPLICATE; return r; end
                if (need > dyn) begin dyn = need; r.extended = 1; end
                if (!tail_valid) begin tail = head + circ - 1; tail_valid = 1; end
            end else if (got.exists(psn)) begin
                r.status = DUPLICATE; return r;
            end
            got[psn] = 1;
            r.sack = 1;
            if (last) begin last_valid = 1; last_psn = psn; end
            return r;
        endfunction
    endclass

    // Seeded linear congruential generator (portable across simulators).
    int unsigned rng_state = 1;
    function automatic int unsigned rnd(input int unsigned hi);   // 0..hi
        rng_state = rng_state * 32'd1664525 + 32'd1013904223;
        return (rng_state >> 8) % (hi + 1);
    endfunction

    // driver-side state
    hd_model model [NC];
    logic [31:0] head [NC];
    logic hv [NC];
    logic [AW-1:0] ha [NC];
    int checked = 0, n_ext = 0, n_merge = 0, n_complete = 0, n_dup = 0, n_oow = 0, n_nomem = 0;

    task automatic send(input int c, input logic [31:0] psn, input bit last, output result_t got);
        @(negedge clk);
        s_conn = 2'(c); s_psn = psn; s_last = last; s_head = head[c];
        s_hdb_valid = hv[c]; s_hdb = ha[c]; s_valid = 1;
        do @(posedge clk); while (!s_ready);
        @(negedge clk);
        s_valid = 0;
        do @(posedge clk); while (!m_valid);
        got = '{m_status, m_head, m_sack, m_merged, m_extended, m_complete, m_hdb_valid};
        if (m_conn !== 2'(c)) $fatal(1, "conn echo mismatch");
        head[c] = m_head;
        hv[c] = m_hdb_valid;
        ha[c] = m_hdb;
        checked++;
        n_ext += m_extended; n_merge += m_merged; n_complete += m_complete;
        n_dup += (m_status == DUPLICATE); n_oow += (m_status == NACK_OOW); n_nomem += (m_status == NO_MEMORY);
    endtask

    task automatic check(input int c, input logic [31:0] psn, input bit last, output result_t got);
        result_t want;
        want = model[c].process(psn, last);
        send(c, psn, last, got);
        if (got !== want)
            $fatal(1, "conn %0d psn %0d: got status=%0d head=%0d sack=%b merged=%b ext=%b complete=%b hdb=%b; model status=%0d head=%0d sack=%b merged=%b ext=%b complete=%b hdb=%b",
                   c, psn, got.status, got.head, got.sack, got.merged, got.extended, got.complete, got.hdb_valid,
                   want.status, want.head, want.sack, want.merged, want.extended, want.complete, want.hdb_valid);
        model[c].head = want.head;
    endtask

    // Directed delivery with explicit expectations as well as the model check.
    task automatic step(input int c, input int psn, input bit last, input int head_after,
                        input bit ext, input bit mrg, input int status = ACCEPTED);
        result_t got;
        check(c, psn, last, got);
        if (got.head != head_after || got.extended != ext || got.merged != mrg || got.status != status)
            $fatal(1, "directed conn %0d psn %0d: head %0d/%0d ext %b/%b merge %b/%b status %0d/%0d",
                   c, psn, got.head, head_after, got.extended, ext, got.merged, mrg, got.status, status);
    endtask

    task automatic expect_used(input string what, input int want);
        if (used != want) $fatal(1, "%s: words used %0d, expected %0d", what, used, want);
    endtask

    // random traffic
    task automatic random_round(input int base_psn);
        int unsigned msg_end [NC];
        bit done [NC];
        bit sent_ok [NC][int unsigned];
        int remaining_conns, c, pick, n;
        int unsigned lo, p, cand [$];
        result_t got;
        for (int i = 0; i < NC; i++) begin
            msg_end[i] = head[i] + MSG_PKTS - 1;
            done[i] = 0;
        end
        remaining_conns = NC;
        while (remaining_conns > 0) begin
            c = rnd(NC-1);
            if (done[c]) continue;
            lo = head[c];
            cand.delete();
            for (int unsigned q = lo; q <= msg_end[c] && q < lo + 220; q++)
                if (!sent_ok[c].exists(q)) cand.push_back(q);
            n = rnd(99);
            if (n < 4) p = lo - 1 - rnd(3);                  // old duplicate
            else if (n < 6) p = lo + 256 + rnd(40);          // beyond the cap
            else if (n < 10 && sent_ok[c].size() > 0) begin             // repeat of a received packet
                p = lo + rnd(219);
            end else if (n < 40 || cand.size() == 0) p = lo;            // the missing head
            else p = cand[rnd(cand.size()-1)];
            if (p > msg_end[c] && n >= 6) p = lo;
            check(c, p, p == msg_end[c], got);
            if (got.status == ACCEPTED || got.status == DUPLICATE) begin
                if (p >= head[c] || got.sack) sent_ok[c][p] = 1;
            end
            if (got.complete) begin
                done[c] = 1;
                remaining_conns--;
                if (hv[c]) $fatal(1, "conn %0d completed but HDB_Addr not released", c);
            end
        end
    endtask

    result_t r;
    initial begin
        rng_state = SEED;
        for (int i = 0; i < NC; i++) begin
            model[i] = new();
            model[i].head = 0;
            head[i] = 0; hv[i] = 0; ha[i] = 0;
        end
        repeat (3) @(negedge clk);
        rst_n = 1;
        wait (mc_ready);

        if (POOL_WORDS >= 128) begin
            // ---- growth and merge (connection 0)
            step(0, 16, 0, 0, 1, 0);    // first OOO packet: INIT + linear growth to 32 bits
            expect_used("after first OOO", 19 + 2);
            step(0, 17, 0, 0, 0, 0);
            step(0, 32, 0, 0, 1, 0);    // grows to 48 bits
            expect_used("after growth to 48", 19 + 3);
            step(0, 33, 0, 0, 0, 0);
            for (int p = 0; p < 15; p++) step(0, p, 0, p + 1, 0, 0);
            step(0, 15, 0, 18, 0, 1);   // head passes the frozen tail: merge
            for (int p = 18; p < 31; p++) step(0, p, 0, p + 1, 0, 0);
            step(0, 31, 0, 34, 0, 0);
            step(0, 33, 0, 34, 0, 0, DUPLICATE);
            step(0, 36, 1, 34, 0, 0);   // last packet arrives out of order
            step(0, 35, 0, 34, 0, 0);
            step(0, 38, 0, 34, 0, 0);   // next message already started out of order
            step(0, 34, 0, 37, 0, 0);   // head passes Last_Seq: complete, but 38 is tracked
            if (!hv[0]) $fatal(1, "bitmap freed while a later packet was still tracked");
            step(0, 40, 1, 37, 0, 0);   // last packet of the second message
            step(0, 37, 0, 39, 0, 0);
            step(0, 39, 0, 41, 0, 0);   // complete with nothing tracked: GC
            if (hv[0]) $fatal(1, "HDB_Addr not released after completion");
            expect_used("after garbage collection", 0);

            // ---- frozen tail limits lookahead (connection 1)
            step(1, 200, 0, 0, 1, 0);                   // linear, tail = 15
            for (int p = 0; p < 10; p++) step(1, p, 0, p + 1, 0, 0);
            step(1, 10 + 250, 0, 10, 0, 0, NACK_OOW);   // delta 250 but index 16+250-6 >= 256
            step(1, 10 + 260, 0, 10, 0, 0, NACK_OOW);   // delta >= 256
            step(1, 5, 0, 10, 0, 0, DUPLICATE);
            step(1, 12, 0, 10, 0, 0);
            step(1, 12, 0, 10, 0, 0, DUPLICATE);

            // ---- random, four connections interleaved on one engine
            for (int round = 0; round < ROUNDS; round++) random_round(0);
            for (int i = 0; i < NC; i++)
                if (hv[i]) $fatal(1, "conn %0d still holds memory", i);
            expect_used("after all random messages", 0);
            if (n_ext == 0 || n_merge == 0 || n_dup == 0 || n_oow == 0 || n_complete < NC * ROUNDS)
                $fatal(1, "coverage: ext=%0d merge=%0d dup=%0d oow=%0d complete=%0d", n_ext, n_merge, n_dup, n_oow, n_complete);
        end else begin
            // ---- small pool: each connection needs 19 + 1 words at least
            result_t g;
            int ok;
            ok = 0;
            for (int c = 0; c < NC; c++) begin
                send(c, 5, 0, g);
                if (g.status == ACCEPTED) ok++;
                else if (g.status != NO_MEMORY || g.hdb_valid) $fatal(1, "expected NO_MEMORY with NULL HDB_Addr");
            end
            if (ok != POOL_WORDS / 20) $fatal(1, "expected %0d connections to fit, got %0d", POOL_WORDS / 20, ok);
            // Growth fails once the pool is full.
            send(0, 200, 0, g);
            if (g.status != NO_MEMORY || !g.hdb_valid) $fatal(1, "expected NO_MEMORY on growth");
            // Complete connection 0: deliver 0..4 (head jumps to 6 because 5 is
            // tracked), then its last packet 6. Garbage collection frees its memory.
            for (int p = 0; p < 5; p++) send(0, p, 0, g);
            if (head[0] != 6) $fatal(1, "expected head 6, got %0d", head[0]);
            send(0, 6, 1, g);
            if (!g.complete || hv[0]) $fatal(1, "connection 0 did not complete and release its memory");
            if (used != (POOL_WORDS / 20 - 1) * 20) $fatal(1, "unexpected occupancy %0d after GC", used);
            // Now the waiting connection can allocate.
            send(NC - 1, 5, 0, g);
            if (g.status != ACCEPTED || !g.hdb_valid) $fatal(1, "allocation after GC failed: status %0d", g.status);
        end

        $display("PASS tb_hd_bitmap pool=%0d checked=%0d extended=%0d merged=%0d duplicates=%0d nacks=%0d no_memory=%0d completions=%0d",
                 POOL_WORDS, checked, n_ext, n_merge, n_dup, n_oow, n_nomem, n_complete);
        $finish;
    end

    initial begin
        #200_000_000;
        $fatal(1, "tb_hd_bitmap timeout");
    end
endmodule
