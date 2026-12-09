# SPDX-License-Identifier: GPL-3.0-only
# Out-of-context timing check at the DDR4 user clock (333 MHz).
create_clock -period 3.000 -name clk [get_ports clk]
set_input_delay 0 -clock clk [get_ports -filter {DIRECTION == IN && NAME != clk}]
set_output_delay 0 -clock clk [get_ports -filter {DIRECTION == OUT}]
