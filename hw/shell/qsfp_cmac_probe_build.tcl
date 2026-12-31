# SPDX-License-Identifier: GPL-3.0-or-later
# Build 100G GTY Quad 227 (4 x 25.78125 Gbps = 103.125 Gbps @ 156.25 MHz K7/K6)
# + CMACE4_X0Y0 (hard 100G MAC + PCS + RS-FEC Unisim) + PRBS-31 + SFF-8636 verification bitstream
# for XCKU5P_SINGLE_QSFP under Vivado Basic license.
# Usage:
#   vivado -mode batch -nojournal -nolog -source qsfp_cmac_probe_build.tcl -tclargs <rtl_sv> <qsfp_xdc> <out_dir>

lassign $argv rtl_sv qsfp_xdc out_dir
set rtl_sv   [file normalize $rtl_sv]
set qsfp_xdc [file normalize $qsfp_xdc]
set out_dir  [file normalize $out_dir]
file mkdir $out_dir

set proj_dir [file join $out_dir "vivado_proj"]
file delete -force $proj_dir
create_project qsfp_cmac_probe $proj_dir -part xcku5p-ffvb676-2-i -force

read_verilog -sv $rtl_sv

create_ip -name gtwizard_ultrascale -vendor xilinx.com -library ip -module_name gtwiz_qsfp28_0
set_property -dict [list \
    CONFIG.CHANNEL_ENABLE              {X0Y12 X0Y13 X0Y14 X0Y15} \
    CONFIG.TX_MASTER_CHANNEL           {X0Y12} \
    CONFIG.RX_MASTER_CHANNEL           {X0Y12} \
    CONFIG.TX_LINE_RATE                {25.78125} \
    CONFIG.RX_LINE_RATE                {25.78125} \
    CONFIG.TX_PLL_TYPE                 {QPLL0} \
    CONFIG.RX_PLL_TYPE                 {QPLL0} \
    CONFIG.TX_REFCLK_FREQUENCY         {156.25} \
    CONFIG.RX_REFCLK_FREQUENCY         {156.25} \
    CONFIG.TX_QPLL_FRACN_NUMERATOR     {8388608} \
    CONFIG.RX_QPLL_FRACN_NUMERATOR     {8388608} \
    CONFIG.TX_USER_DATA_WIDTH          {80} \
    CONFIG.TX_INT_DATA_WIDTH           {80} \
    CONFIG.RX_USER_DATA_WIDTH          {80} \
    CONFIG.RX_INT_DATA_WIDTH           {80} \
    CONFIG.TX_REFCLK_SOURCE            {X0Y12 clk0 X0Y13 clk0 X0Y14 clk0 X0Y15 clk0} \
    CONFIG.RX_REFCLK_SOURCE            {X0Y12 clk0 X0Y13 clk0 X0Y14 clk0 X0Y15 clk0} \
    CONFIG.FREERUN_FREQUENCY           {100.00} \
    CONFIG.LOCATE_COMMON               {CORE} \
    CONFIG.LOCATE_RESET_CONTROLLER     {CORE} \
    CONFIG.LOCATE_TX_USER_CLOCKING     {CORE} \
    CONFIG.LOCATE_RX_USER_CLOCKING     {CORE} \
    CONFIG.LOCATE_USER_DATA_WIDTH_SIZING {CORE} \
    CONFIG.ENABLE_OPTIONAL_PORTS       {loopback_in txprbssel_in rxprbssel_in rxprbserr_out rxprbscntreset_in rxcdrlock_out qpll0lock_out} \
] [get_ips gtwiz_qsfp28_0]
generate_target all [get_ips gtwiz_qsfp28_0]
synth_ip [get_ips gtwiz_qsfp28_0]

create_ip -name vio -vendor xilinx.com -library ip -module_name vio_0
set_property -dict [list \
    CONFIG.C_NUM_PROBE_IN        {5} \
    CONFIG.C_PROBE_IN0_WIDTH     {32} \
    CONFIG.C_PROBE_IN1_WIDTH     {32} \
    CONFIG.C_PROBE_IN2_WIDTH     {32} \
    CONFIG.C_PROBE_IN3_WIDTH     {32} \
    CONFIG.C_PROBE_IN4_WIDTH     {32} \
    CONFIG.C_NUM_PROBE_OUT       {1} \
    CONFIG.C_PROBE_OUT0_WIDTH    {32} \
    CONFIG.C_PROBE_OUT0_INIT_VAL {0x00000805} \
] [get_ips vio_0]
# Note: INIT_VAL 0x0805 enables PRBS-31 (bit 11), LP_MODE=0 (bit 2 = E11 low), MOD_SEL_L=0 (bit 0 = J9 low)!
generate_target all [get_ips vio_0]
synth_ip [get_ips vio_0]

set sys_xdc [file join $out_dir "sys_and_bit.xdc"]
set fp [open $sys_xdc w]
puts $fp {
set_property PACKAGE_PIN H23 [get_ports sys_clk_p]
set_property PACKAGE_PIN H24 [get_ports sys_clk_n]
set_property IOSTANDARD DIFF_POD12_DCI [get_ports {sys_clk_p sys_clk_n}]
set_property INTERNAL_VREF 0.6 [get_iobanks 66]
create_clock -name sys_clk -period 10.000 [get_ports sys_clk_p]

set_clock_groups -asynchronous -group [get_clocks sys_clk -include_generated_clocks]

set_false_path -from [get_ports {qsfp_scl_io qsfp_sda_io qsfp_mod_sel_l_io qsfp_reset_l_io qsfp_lp_mode_io qsfp_interrupt_l qsfp_mod_prsn_l}]
set_false_path -to   [get_ports {qsfp_scl_io qsfp_sda_io qsfp_mod_sel_l_io qsfp_reset_l_io qsfp_lp_mode_io}]

set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
set_property BITSTREAM.CONFIG.UNUSEDPIN PULLDOWN [current_design]
set_property BITSTREAM.CONFIG.USR_ACCESS TIMESTAMP [current_design]
}
close $fp

read_xdc $qsfp_xdc
read_xdc $sys_xdc

synth_design -top fwe_qsfp_cmac_probe -part xcku5p-ffvb676-2-i
if {[llength [get_debug_cores -quiet dbg_hub]] > 0} {
    set_property C_CLK_INPUT_FREQ_HZ 100000000 [get_debug_cores dbg_hub]
    set_property C_ENABLE_CLK_DIVIDER true [get_debug_cores dbg_hub]
}
opt_design
place_design
route_design

report_utilization    -file [file join $out_dir "utilization.rpt"]
report_utilization    -hierarchical -file [file join $out_dir "util_hier.rpt"]
report_timing_summary -file [file join $out_dir "timing_summary.rpt"]
write_debug_probes    -force [file join $out_dir "qsfp_cmac_probe.ltx"]
write_bitstream       -force [file join $out_dir "qsfp_cmac_probe.bit"]
puts "CMAC_GTWIZ_100G_PROBE_BUILD_COMPLETE"
exit
