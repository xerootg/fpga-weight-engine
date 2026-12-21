# SPDX-License-Identifier: GPL-3.0-only
# OOC timing for the 333 <-> 666 MHz CDC FIFO: two unrelated clocks (gray-pointer FIFO).
create_clock -period 3.000 -name wclk [get_ports wclk]
create_clock -period 1.500 -name rclk [get_ports rclk]
set_clock_groups -asynchronous -group wclk -group rclk
set_input_delay 0 -clock wclk [get_ports -filter {DIRECTION == IN && NAME != wclk && NAME != rclk}]
set_input_delay 0 -clock rclk [get_ports -filter {DIRECTION == IN && NAME == rclk}]
set_output_delay 0 -clock wclk [get_ports -filter {DIRECTION == OUT}]
