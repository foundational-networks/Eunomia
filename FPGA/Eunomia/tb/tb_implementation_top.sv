`timescale 1ns/1ps
// Run the implementation harness for CYCLES clocks. Check bypass, bitmap
// growth, retransmission and valid sender feedback across all engines.
module tb_implementation_top #(parameter int RX_ENGINES = 1, parameter int CYCLES = 200000);
    bit clk = 0;
    always #4 clk = ~clk;
    bit rst_n = 0;
    wire observation_bit;

    eunomia_implementation_top #(.RX_ENGINES(RX_ENGINES)) dut (.clk(clk), .rst_n(rst_n), .observation_bit(observation_bit));

    int bypass = 0, engine = 0, extended = 0, merged = 0, complete = 0, nack = 0, peak_words = 0;
    int engine_resp [RX_ENGINES];
    always @(posedge clk) if (dut.core.r_valid) begin
        if (dut.core.r_bypass) bypass++;
        else begin engine++; engine_resp[dut.core.r_engine]++; end
        extended += dut.core.r_extended;
        merged += dut.core.r_merged;
        complete += dut.core.r_complete;
        nack += (dut.core.r_status >= 2);
    end
    always @(posedge clk) if (int'(dut.words_used) > peak_words) peak_words = dut.words_used;

    initial begin
        foreach (engine_resp[e]) engine_resp[e] = 0;
        repeat (4) @(negedge clk);
        rst_n = 1;
        repeat (CYCLES) @(negedge clk);
        $display("STATS bypass=%0d engine=%0d extended=%0d merged=%0d complete=%0d nack=%0d peak_words=%0d retries=%0d bad_feedback=%0d",
                 bypass, engine, extended, merged, complete, nack, peak_words, dut.retries, dut.bad_feedback);
        for (int e = 0; e < RX_ENGINES; e++) $display("STATS engine %0d responses=%0d", e, engine_resp[e]);
        if (dut.bad_feedback != 0) $fatal(1, "sender saw invalid feedback");
        if (bypass == 0 || engine == 0 || extended == 0 || complete == 0 || peak_words == 0 || dut.retries == 0)
            $fatal(1, "harness does not exercise all paths");
        for (int e = 0; e < RX_ENGINES; e++)
            if (engine_resp[e] == 0) $fatal(1, "engine %0d never used", e);
        $display("PASS tb_implementation_top engines=%0d", RX_ENGINES);
        $finish;
    end
endmodule
