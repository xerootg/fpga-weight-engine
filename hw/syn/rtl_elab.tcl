# SPDX-License-Identifier: GPL-3.0-only
# RTL elaboration only (no synthesis): checks that Vivado synthesis parses and elaborates the engine top.
# Usage: vivado -mode batch -nojournal -source hw/syn/rtl_elab.tcl -tclargs <repo> [top]
set repo [file normalize [lindex $argv 0]]
set top [expr {[llength $argv] > 1 ? [lindex $argv 1] : "fwe_axi_wrap"}]
set_param general.maxThreads 2
read_verilog -sv [lsort [glob $repo/hw/rtl/*.sv]]
read_verilog [glob $repo/hw/rtl/*.v]
synth_design -rtl -top $top -part xcku5p-ffvb676-2-i
puts "ELABNOTE OK $top"
