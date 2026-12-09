# Out-of-context synthesis of hamming_select on the XCKU5P at 333 MHz (MIG user clock). Lab sketch.
read_verilog -sv hamming_select.sv
synth_design -top hamming_select -part xcku5p-ffvb676-2-e -mode out_of_context -flatten_hierarchy rebuilt
create_clock -period 3.0 -name clk [get_ports clk]
opt_design
place_design
route_design
report_utilization -file util.rpt
report_timing_summary -file timing.rpt
