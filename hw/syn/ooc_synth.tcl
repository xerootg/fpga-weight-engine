# SPDX-License-Identifier: GPL-3.0-only
# Out-of-context synthesis of one block for a timing check (no retiming).
# Usage: vivado -mode batch -nojournal -source hw/syn/ooc_synth.tcl -tclargs <top> <out dir> <source.sv>...
# Example: ... -tclargs fp32_fma build/ooc_fma hw/rtl/fp32_fma.sv
# The whole fwe_dot_top needs more than 4 GiB; check it with the large submodules given as black-box stubs.
set top [lindex $argv 0]
set out [lindex $argv 1]
set srcs [lrange $argv 2 end]
set xdcf "ooc.xdc"
if {[llength $srcs] > 0 && [string match "*.xdc" [lindex $srcs end]]} {
    set xdcf [lindex $srcs end]
    set srcs [lrange $srcs 0 end-1]
}
set here [file dirname [file normalize [info script]]]
file mkdir $out
set_param general.maxThreads 4
read_verilog -sv $srcs
read_xdc -mode out_of_context [file join $here $xdcf]
synth_design -top $top -part xcku5p-ffvb676-2-i -mode out_of_context -flatten_hierarchy rebuilt
report_utilization -file [file join $out util.rpt]
report_timing_summary -max_paths 10 -file [file join $out timing.rpt]
report_timing -max_paths 30 -nworst 1 -unique_pins -file [file join $out paths.rpt]
