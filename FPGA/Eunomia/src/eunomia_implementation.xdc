# Board-independent utilization and timing harness: no pin locations, no
# bitstream. 125 MHz target clock.
create_clock -name core_clk -period 8.000 [get_ports clk]
set_clock_uncertainty 0.100 [get_clocks core_clk]
set_false_path -from [get_ports rst_n]
set_output_delay -clock core_clk -max 1.600 [get_ports observation_bit]
set_output_delay -clock core_clk -min 0.000 [get_ports observation_bit]
