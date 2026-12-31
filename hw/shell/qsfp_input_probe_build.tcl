# SPDX-License-Identifier: GPL-3.0-or-later
# Build three pure-input volatile-JTAG probe bitstreams (nopull, pulldown, pullup)
# + 8x GTY MGTREFCLK frequency counter for XCKU5P_SINGLE_QSFP.
# Usage:
#   vivado -mode batch -nojournal -nolog -source qsfp_input_probe_build.tcl -tclargs <rtl_sv> <out_dir>

set rtl_sv  [file normalize [lindex $argv 0]]
set out_dir [file normalize [lindex $argv 1]]
file mkdir $out_dir

set proj_dir [file join $out_dir "vivado_proj"]
set vio_xci  [file join $proj_dir "qsfp_input_probe.srcs/sources_1/ip/vio_0/vio_0.xci"]
if {[file isfile $vio_xci]} {
    open_project [file join $proj_dir "qsfp_input_probe.xpr"]
} else {
    file delete -force $proj_dir
    create_project qsfp_input_probe $proj_dir -part xcku5p-ffvb676-2-i -force
    read_verilog -sv $rtl_sv
    create_ip -name vio -vendor xilinx.com -library ip -module_name vio_0
    set_property -dict [list \
        CONFIG.C_NUM_PROBE_OUT {0} \
        CONFIG.C_NUM_PROBE_IN  {12} \
        CONFIG.C_PROBE_IN0_WIDTH  {24} \
        CONFIG.C_PROBE_IN1_WIDTH  {24} \
        CONFIG.C_PROBE_IN2_WIDTH  {24} \
        CONFIG.C_PROBE_IN3_WIDTH  {32} \
        CONFIG.C_PROBE_IN4_WIDTH  {32} \
        CONFIG.C_PROBE_IN5_WIDTH  {32} \
        CONFIG.C_PROBE_IN6_WIDTH  {32} \
        CONFIG.C_PROBE_IN7_WIDTH  {32} \
        CONFIG.C_PROBE_IN8_WIDTH  {32} \
        CONFIG.C_PROBE_IN9_WIDTH  {32} \
        CONFIG.C_PROBE_IN10_WIDTH {32} \
        CONFIG.C_PROBE_IN11_WIDTH {32} \
    ] [get_ips vio_0]
    generate_target all [get_ips vio_0]
    synth_ip [get_ips vio_0]
}

set xdc_path [file join $out_dir "qsfp_input_probe.xdc"]
set fp [open $xdc_path w]
puts $fp {
# 100.000 MHz differential system clock on Bank 66 (1.2V HP bank)
set_property PACKAGE_PIN H23 [get_ports sys_clk_p]
set_property PACKAGE_PIN H24 [get_ports sys_clk_n]
set_property IOSTANDARD DIFF_POD12_DCI [get_ports {sys_clk_p sys_clk_n}]
set_property INTERNAL_VREF 0.6 [get_iobanks 66]
create_clock -name sys_clk -period 10.000 [get_ports sys_clk_p]

# 8x GTY MGTREFCLK pairs across Quads 224..227
set_property PACKAGE_PIN AB7 [get_ports {gty_refclk_p[0]}]
set_property PACKAGE_PIN AB6 [get_ports {gty_refclk_n[0]}]
set_property PACKAGE_PIN Y7  [get_ports {gty_refclk_p[1]}]
set_property PACKAGE_PIN Y6  [get_ports {gty_refclk_n[1]}]
set_property PACKAGE_PIN V7  [get_ports {gty_refclk_p[2]}]
set_property PACKAGE_PIN V6  [get_ports {gty_refclk_n[2]}]
set_property PACKAGE_PIN T7  [get_ports {gty_refclk_p[3]}]
set_property PACKAGE_PIN T6  [get_ports {gty_refclk_n[3]}]
set_property PACKAGE_PIN P7  [get_ports {gty_refclk_p[4]}]
set_property PACKAGE_PIN P6  [get_ports {gty_refclk_n[4]}]
set_property PACKAGE_PIN M7  [get_ports {gty_refclk_p[5]}]
set_property PACKAGE_PIN M6  [get_ports {gty_refclk_n[5]}]
set_property PACKAGE_PIN K7  [get_ports {gty_refclk_p[6]}]
set_property PACKAGE_PIN K6  [get_ports {gty_refclk_n[6]}]
set_property PACKAGE_PIN H7  [get_ports {gty_refclk_p[7]}]
set_property PACKAGE_PIN H6  [get_ports {gty_refclk_n[7]}]

for {set i 0} {$i < 8} {incr i} {
    create_clock -name gty_refclk_${i} -period 3.100 [get_ports "gty_refclk_p\[$i\]"]
    set_clock_groups -asynchronous -group [get_clocks gty_refclk_${i} -include_generated_clocks]
}
set_clock_groups -asynchronous -group [get_clocks sys_clk -include_generated_clocks]

# Bank 84 (3.3V HD)
set_property IOSTANDARD LVCMOS33 [get_ports {bank_84[*]}]
set_property PACKAGE_PIN W13  [get_ports {bank_84[0]}]
set_property PACKAGE_PIN W12  [get_ports {bank_84[1]}]
set_property PACKAGE_PIN AA13 [get_ports {bank_84[2]}]
set_property PACKAGE_PIN Y13  [get_ports {bank_84[3]}]
set_property PACKAGE_PIN W15  [get_ports {bank_84[4]}]
set_property PACKAGE_PIN W14  [get_ports {bank_84[5]}]
set_property PACKAGE_PIN Y16  [get_ports {bank_84[6]}]
set_property PACKAGE_PIN W16  [get_ports {bank_84[7]}]
set_property PACKAGE_PIN AB14 [get_ports {bank_84[8]}]
set_property PACKAGE_PIN AA14 [get_ports {bank_84[9]}]
set_property PACKAGE_PIN AA15 [get_ports {bank_84[10]}]
set_property PACKAGE_PIN Y15  [get_ports {bank_84[11]}]
set_property PACKAGE_PIN AB16 [get_ports {bank_84[12]}]
set_property PACKAGE_PIN AB15 [get_ports {bank_84[13]}]
set_property PACKAGE_PIN AC14 [get_ports {bank_84[14]}]
set_property PACKAGE_PIN AC13 [get_ports {bank_84[15]}]
set_property PACKAGE_PIN AD14 [get_ports {bank_84[16]}]
set_property PACKAGE_PIN AD13 [get_ports {bank_84[17]}]
set_property PACKAGE_PIN AE15 [get_ports {bank_84[18]}]
set_property PACKAGE_PIN AD15 [get_ports {bank_84[19]}]
set_property PACKAGE_PIN AF13 [get_ports {bank_84[20]}]
set_property PACKAGE_PIN AE13 [get_ports {bank_84[21]}]
set_property PACKAGE_PIN AF15 [get_ports {bank_84[22]}]
set_property PACKAGE_PIN AF14 [get_ports {bank_84[23]}]

# Bank 86 (3.3V HD; bank_86[22] = K9 = PCI_PERSTN kept NOPULL always)
set_property IOSTANDARD LVCMOS33 [get_ports {bank_86[*]}]
set_property PACKAGE_PIN B11  [get_ports {bank_86[0]}]
set_property PACKAGE_PIN C11  [get_ports {bank_86[1]}]
set_property PACKAGE_PIN A10  [get_ports {bank_86[2]}]
set_property PACKAGE_PIN B10  [get_ports {bank_86[3]}]
set_property PACKAGE_PIN A9   [get_ports {bank_86[4]}]
set_property PACKAGE_PIN B9   [get_ports {bank_86[5]}]
set_property PACKAGE_PIN C9   [get_ports {bank_86[6]}]
set_property PACKAGE_PIN D9   [get_ports {bank_86[7]}]
set_property PACKAGE_PIN D10  [get_ports {bank_86[8]}]
set_property PACKAGE_PIN D11  [get_ports {bank_86[9]}]
set_property PACKAGE_PIN E10  [get_ports {bank_86[10]}]
set_property PACKAGE_PIN E11  [get_ports {bank_86[11]}]
set_property PACKAGE_PIN F9   [get_ports {bank_86[12]}]
set_property PACKAGE_PIN F10  [get_ports {bank_86[13]}]
set_property PACKAGE_PIN G9   [get_ports {bank_86[14]}]
set_property PACKAGE_PIN G10  [get_ports {bank_86[15]}]
set_property PACKAGE_PIN G11  [get_ports {bank_86[16]}]
set_property PACKAGE_PIN H11  [get_ports {bank_86[17]}]
set_property PACKAGE_PIN H9   [get_ports {bank_86[18]}]
set_property PACKAGE_PIN J9   [get_ports {bank_86[19]}]
set_property PACKAGE_PIN J10  [get_ports {bank_86[20]}]
set_property PACKAGE_PIN J11  [get_ports {bank_86[21]}]
set_property PACKAGE_PIN K9   [get_ports {bank_86[22]}]
set_property PACKAGE_PIN K10  [get_ports {bank_86[23]}]

# Bank 87 (3.3V HD)
set_property IOSTANDARD LVCMOS33 [get_ports {bank_87[*]}]
set_property PACKAGE_PIN A14  [get_ports {bank_87[0]}]
set_property PACKAGE_PIN B14  [get_ports {bank_87[1]}]
set_property PACKAGE_PIN A12  [get_ports {bank_87[2]}]
set_property PACKAGE_PIN A13  [get_ports {bank_87[3]}]
set_property PACKAGE_PIN B12  [get_ports {bank_87[4]}]
set_property PACKAGE_PIN C12  [get_ports {bank_87[5]}]
set_property PACKAGE_PIN C13  [get_ports {bank_87[6]}]
set_property PACKAGE_PIN C14  [get_ports {bank_87[7]}]
set_property PACKAGE_PIN D13  [get_ports {bank_87[8]}]
set_property PACKAGE_PIN D14  [get_ports {bank_87[9]}]
set_property PACKAGE_PIN E12  [get_ports {bank_87[10]}]
set_property PACKAGE_PIN E13  [get_ports {bank_87[11]}]
set_property PACKAGE_PIN F13  [get_ports {bank_87[12]}]
set_property PACKAGE_PIN F14  [get_ports {bank_87[13]}]
set_property PACKAGE_PIN F12  [get_ports {bank_87[14]}]
set_property PACKAGE_PIN G12  [get_ports {bank_87[15]}]
set_property PACKAGE_PIN J14  [get_ports {bank_87[16]}]
set_property PACKAGE_PIN J15  [get_ports {bank_87[17]}]
set_property PACKAGE_PIN G14  [get_ports {bank_87[18]}]
set_property PACKAGE_PIN H14  [get_ports {bank_87[19]}]
set_property PACKAGE_PIN H13  [get_ports {bank_87[20]}]
set_property PACKAGE_PIN J13  [get_ports {bank_87[21]}]
set_property PACKAGE_PIN H12  [get_ports {bank_87[22]}]
set_property PACKAGE_PIN J12  [get_ports {bank_87[23]}]

set_false_path -from [get_ports {bank_84[*] bank_86[*] bank_87[*]}]

set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
set_property BITSTREAM.CONFIG.UNUSEDPIN PULLDOWN [current_design]
set_property BITSTREAM.CONFIG.USR_ACCESS TIMESTAMP [current_design]
}
close $fp

read_xdc $xdc_path

synth_design -top fwe_qsfp_input_probe -part xcku5p-ffvb676-2-i
if {[llength [get_debug_cores -quiet dbg_hub]] > 0} {
    set_property C_CLK_INPUT_FREQ_HZ 100000000 [get_debug_cores dbg_hub]
    set_property C_ENABLE_CLK_DIVIDER true [get_debug_cores dbg_hub]
}
opt_design
place_design
route_design

report_timing_summary -file [file join $out_dir "timing_summary.rpt"]
write_checkpoint -force [file join $out_dir "routed.dcp"]
write_debug_probes -force [file join $out_dir "qsfp_input_probe.ltx"]

set pull_ports [get_ports -filter {NAME =~ "bank_8*" && NAME != "bank_86[22]"}]
set_property PULLTYPE NONE [get_ports {bank_86[22]}]

# Variant 1: NOPULL
set_property PULLTYPE NONE $pull_ports
write_bitstream -force [file join $out_dir "qsfp_input_probe_nopull.bit"]

# Variant 2: PULLDOWN
set_property PULLTYPE PULLDOWN $pull_ports
write_bitstream -force [file join $out_dir "qsfp_input_probe_pulldown.bit"]

# Variant 3: PULLUP
set_property PULLTYPE PULLUP $pull_ports
write_bitstream -force [file join $out_dir "qsfp_input_probe_pullup.bit"]

puts "BUILD_COMPLETE: nopull, pulldown, pullup bitstreams generated."
exit
