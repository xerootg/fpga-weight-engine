# SPDX-License-Identifier: GPL-3.0-or-later
# Build volatile-JTAG 13-pin multiplexed open-drain SFF-8636 I2C + GPIO diagnostics bitstream
# for XCKU5P_SINGLE_QSFP.
# Usage:
#   vivado -mode batch -nojournal -nolog -source qsfp_i2c_probe_build.tcl -tclargs <rtl_sv> <out_dir>

set rtl_sv  [file normalize [lindex $argv 0]]
set out_dir [file normalize [lindex $argv 1]]
file mkdir $out_dir

set proj_dir [file join $out_dir "vivado_proj"]
file delete -force $proj_dir
create_project qsfp_i2c_probe $proj_dir -part xcku5p-ffvb676-2-i -force

read_verilog -sv $rtl_sv

create_ip -name vio -vendor xilinx.com -library ip -module_name vio_0
set_property -dict [list \
    CONFIG.C_NUM_PROBE_IN        {6} \
    CONFIG.C_PROBE_IN0_WIDTH     {32} \
    CONFIG.C_PROBE_IN1_WIDTH     {32} \
    CONFIG.C_PROBE_IN2_WIDTH     {32} \
    CONFIG.C_PROBE_IN3_WIDTH     {32} \
    CONFIG.C_PROBE_IN4_WIDTH     {32} \
    CONFIG.C_PROBE_IN5_WIDTH     {32} \
    CONFIG.C_NUM_PROBE_OUT       {2} \
    CONFIG.C_PROBE_OUT0_WIDTH    {32} \
    CONFIG.C_PROBE_OUT0_INIT_VAL {0x1E000000} \
    CONFIG.C_PROBE_OUT1_WIDTH    {32} \
    CONFIG.C_PROBE_OUT1_INIT_VAL {0x0001E000} \
] [get_ips vio_0]
generate_target all [get_ips vio_0]
synth_ip [get_ips vio_0]

set xdc_path [file join $out_dir "qsfp_i2c_probe.xdc"]
set fp [open $xdc_path w]
puts $fp {
# 100.000 MHz differential system clock on Bank 66 (1.2V HP bank)
set_property PACKAGE_PIN H23 [get_ports sys_clk_p]
set_property PACKAGE_PIN H24 [get_ports sys_clk_n]
set_property IOSTANDARD DIFF_POD12_DCI [get_ports {sys_clk_p sys_clk_n}]
set_property INTERNAL_VREF 0.6 [get_iobanks 66]
create_clock -name sys_clk -period 10.000 [get_ports sys_clk_p]

# All 13 verified EXT_PULL_HIGH 3.3V HD-bank pins (Banks 86 & 87), open-drain 4 mA SLOW slew
set_property -dict {IOSTANDARD LVCMOS33 DRIVE 4 SLEW SLOW} [get_ports {qsfp_cand_io[*]}]
set_property PACKAGE_PIN A10 [get_ports {qsfp_cand_io[0]}]
set_property PACKAGE_PIN A9  [get_ports {qsfp_cand_io[1]}]
set_property PACKAGE_PIN E11 [get_ports {qsfp_cand_io[2]}]
set_property PACKAGE_PIN F9  [get_ports {qsfp_cand_io[3]}]
set_property PACKAGE_PIN G9  [get_ports {qsfp_cand_io[4]}]
set_property PACKAGE_PIN H11 [get_ports {qsfp_cand_io[5]}]
set_property PACKAGE_PIN H9  [get_ports {qsfp_cand_io[6]}]
set_property PACKAGE_PIN J9  [get_ports {qsfp_cand_io[7]}]
set_property PACKAGE_PIN J10 [get_ports {qsfp_cand_io[8]}]
set_property PACKAGE_PIN J11 [get_ports {qsfp_cand_io[9]}]
set_property PACKAGE_PIN C12 [get_ports {qsfp_cand_io[10]}]
set_property PACKAGE_PIN H12 [get_ports {qsfp_cand_io[11]}]
set_property PACKAGE_PIN J12 [get_ports {qsfp_cand_io[12]}]

# All 7 verified EXT_TIED_LOW 3.3V HD-bank pins (pure inputs)
set_property IOSTANDARD LVCMOS33 [get_ports {tied_low_in[*]}]
set_property PACKAGE_PIN C14 [get_ports {tied_low_in[0]}]
set_property PACKAGE_PIN C9  [get_ports {tied_low_in[1]}]
set_property PACKAGE_PIN G10 [get_ports {tied_low_in[2]}]
set_property PACKAGE_PIN D13 [get_ports {tied_low_in[3]}]
set_property PACKAGE_PIN D14 [get_ports {tied_low_in[4]}]
set_property PACKAGE_PIN E12 [get_ports {tied_low_in[5]}]
set_property PACKAGE_PIN F12 [get_ports {tied_low_in[6]}]

set_false_path -from [get_ports {qsfp_cand_io[*] tied_low_in[*]}]
set_false_path -to   [get_ports {qsfp_cand_io[*]}]

set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
set_property BITSTREAM.CONFIG.UNUSEDPIN PULLDOWN [current_design]
set_property BITSTREAM.CONFIG.USR_ACCESS TIMESTAMP [current_design]
}
close $fp

read_xdc $xdc_path

synth_design -top fwe_qsfp_i2c_probe -part xcku5p-ffvb676-2-i
if {[llength [get_debug_cores -quiet dbg_hub]] > 0} {
    set_property C_CLK_INPUT_FREQ_HZ 100000000 [get_debug_cores dbg_hub]
    set_property C_ENABLE_CLK_DIVIDER true [get_debug_cores dbg_hub]
}
opt_design
place_design
route_design

write_debug_probes -force [file join $out_dir "qsfp_i2c_probe.ltx"]
write_bitstream -force [file join $out_dir "qsfp_i2c_probe.bit"]
puts "I2C_MUX_PROBE_BUILD_COMPLETE"
exit
