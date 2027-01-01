# SPDX-License-Identifier: GPL-3.0-only
#
# M7 Unified Production Shell:
#   - Full M6 UltraRAM-BAR + 2 GiB DDR4-2666 + fwe_0 engine + axi_quad_spi_0 (BAR0 + 0x0000)
#   - Adds Vivado BASIC-licensed 4-lane 100G QSFP28 link on GTY Quad 227 (X0Y12..X0Y15 @
#     4 x 25.78125 Gbps = 103.125 Gbps, 156.25 MHz MGTREFCLK0_227 K7/K6, Asynchronous 64B/66B
#     Gearbox @ 390.625 MHz):
#       * fwe_qsfp_0        (fwe_qsfp_100g_wrap inside BD mapped at BAR0 + 0x5000..0x5FFF)
#       * gtwiz_qsfp28_100g (project-level create_ip xilinx.com:ip:gtwizard_ultrascale:1.7)
#       * vio_qsfp_0        (project-level create_ip xilinx.com:ip:vio:3.0 for Card #2 JTAG)
#       * m7_qsfp_100g_top  (top-level Verilog wrapper wiring BD + gtwiz_qsfp28_100g + vio_qsfp_0)
#   - Generates reports/m7_qsfp_100g.{bit,ltx,mcs,bin,prm}
#
# Usage (from an empty build directory):
#   vivado -mode batch -nojournal -source m7_qsfp_100g_build.tcl \
#          -tclargs <fpga_sio> <repo> [jobs] [validate|full]

set m7_sio       [file normalize [lindex $argv 0]]
set m7_repo      [file normalize [lindex $argv 1]]
set m7_jobs      [expr {[llength $argv] > 2 ? [lindex $argv 2] : 1}]
set m7_mode      [expr {[llength $argv] > 3 ? [lindex $argv 3] : "full"}]
if {$m7_mode ni {validate full}} { error "4th arg must be validate or full (got $m7_mode)" }

# Build M6 BD in validate mode first
set m7_orig_argv $argv
set argv [list $m7_sio $m7_repo $m7_jobs validate]
source $m7_repo/hw/shell/p2p_uram_bar_build.tcl
set argv $m7_orig_argv

# Add verified XCKU5P_SINGLE_QSFP QSFP28 constraints
set qsfp_xdc [file normalize "$m7_repo/hw/shell/xcku5p_single_qsfp.xdc"]
add_files -fileset constrs_1 -norecurse $qsfp_xdc
set_property file_type XDC [get_files -of_objects [get_filesets constrs_1] [list "*$qsfp_xdc"]]

open_bd_design [get_files XCKU5P_SINGLE_QSFP_dma_ddr4.bd]

# 1. Instantiate fwe_qsfp_100g_wrap inside BD and wire to ui_clk, MIG status, and BAR0 + 0x5000
create_bd_cell -type module -reference fwe_qsfp_100g_wrap fwe_qsfp_0

connect_bd_net [get_bd_pins ddr4_0/c0_ddr4_ui_clk]              [get_bd_pins fwe_qsfp_0/clk]
connect_bd_net [get_bd_pins rst_ddr4_0_333M/peripheral_aresetn] [get_bd_pins fwe_qsfp_0/aresetn]
connect_bd_net [get_bd_pins ddr4_0/c0_init_calib_complete]      [get_bd_pins fwe_qsfp_0/ddr4_calib_done]
connect_bd_net [get_bd_pins ddr4_0/dbg_bus]                     [get_bd_pins fwe_qsfp_0/mig_dbg]

# 2. Export GTY, VIO, and QSFP28 management pins of fwe_qsfp_0 to BD boundary for m7_qsfp_100g_top
proc export_qsfp_pin {dir name {msb -1}} {
    if {$msb >= 0} {
        create_bd_port -dir $dir -from $msb -to 0 $name
    } else {
        create_bd_port -dir $dir $name
    }
    connect_bd_net [get_bd_ports $name] [get_bd_pins fwe_qsfp_0/$name]
}

export_qsfp_pin I  qsfp_refclk_p
export_qsfp_pin I  qsfp_refclk_n
export_qsfp_pin O  qsfp_gtrefclk00_out
export_qsfp_pin O  freerun_clk_out

export_qsfp_pin I  tx_usrclk2
export_qsfp_pin I  rx_usrclk2
export_qsfp_pin O  gt_userclk_tx_reset_out
export_qsfp_pin O  gt_userclk_rx_reset_out
export_qsfp_pin O  gt_reset_all_out
export_qsfp_pin I  qpll0lock_in
export_qsfp_pin I  tx_reset_done_in
export_qsfp_pin I  rx_reset_done_in
export_qsfp_pin I  rx_cdr_stable_in
export_qsfp_pin I  gtpowergood_in       3
export_qsfp_pin I  rxcdrlock_in         3
export_qsfp_pin I  txpmaresetdone_in    3
export_qsfp_pin I  rxpmaresetdone_in    3
export_qsfp_pin I  txprgdivresetdone_in 3
export_qsfp_pin I  rxprgdivresetdone_in 3
export_qsfp_pin O  gt_loopback_out      11
export_qsfp_pin O  gt_txpolarity_out    3
export_qsfp_pin O  gt_rxpolarity_out    3
export_qsfp_pin O  gt_rxgearboxslip_out 3
export_qsfp_pin O  gt_txsequence_out    27
export_qsfp_pin O  gt_txheader_out      23
export_qsfp_pin O  gt_userdata_tx_out   255
export_qsfp_pin I  gt_userdata_rx_in    255
export_qsfp_pin I  gt_rxheader_in       23
export_qsfp_pin I  gt_rxdatavalid_in    7
export_qsfp_pin I  gt_rxheadervalid_in  7

for {set i 0} {$i < 10} {incr i} {
    export_qsfp_pin O vio_probe_in${i} 31
}
export_qsfp_pin I  vio_probe_out0 31

export_qsfp_pin IO qsfp_scl_io
export_qsfp_pin IO qsfp_sda_io
export_qsfp_pin IO qsfp_mod_sel_l_io
export_qsfp_pin IO qsfp_reset_l_io
export_qsfp_pin IO qsfp_lp_mode_io
export_qsfp_pin I  qsfp_interrupt_l
export_qsfp_pin I  qsfp_mod_prsn_l

# 3. Map fwe_qsfp_0/s_axil onto axi_smc_1/M06_AXI at BAR0 + 0x5000 (4 KiB),
#    and wire fwe_qsfp_0/m_axi + fwe_qsfp_0/m_axil on pure single-clock 333.25 MHz ui_clk
#    SmartConnects so BOTH Card #1 (on PCIe) and Card #2 (standalone off-PCIe, where
#    xdma_0/axi_aclk is stopped and xdma_0/axi_aresetn is 0) come out of reset cleanly.
set_property CONFIG.NUM_MI 7 [get_bd_cells axi_smc_1]
connect_bd_intf_net [get_bd_intf_pins axi_smc_1/M06_AXI] [get_bd_intf_pins fwe_qsfp_0/s_axil]

# 3a. Decouple xdma_0/M_AXI (250 MHz PCIe clock) through 1-to-1 axi_smc_xdma so the main
#     256-bit data switchboard axi_smc runs on a single always-live clock (333.25 MHz ui_clk).
delete_bd_objs [get_bd_intf_nets -of_objects [get_bd_intf_pins axi_smc/S00_AXI]]
disconnect_bd_net [get_bd_nets -of_objects [get_bd_pins axi_smc/aclk1]]   [get_bd_pins axi_smc/aclk1]
disconnect_bd_net [get_bd_nets -of_objects [get_bd_pins axi_smc/aresetn]] [get_bd_pins axi_smc/aresetn]

create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 axi_smc_xdma
set_property -dict [list CONFIG.NUM_SI 1 CONFIG.NUM_MI 1 CONFIG.NUM_CLKS 2] [get_bd_cells axi_smc_xdma]
connect_bd_net [get_bd_pins ddr4_0/c0_ddr4_ui_clk] [get_bd_pins axi_smc_xdma/aclk]
connect_bd_net [get_bd_pins xdma_0/axi_aclk]       [get_bd_pins axi_smc_xdma/aclk1]
connect_bd_net [get_bd_pins axi_smc_rst_and/Res]   [get_bd_pins axi_smc_xdma/aresetn]

set_property -dict [list CONFIG.NUM_SI 3 CONFIG.NUM_MI 2 CONFIG.NUM_CLKS 1] [get_bd_cells axi_smc]
connect_bd_net [get_bd_pins rst_ddr4_0_333M/peripheral_aresetn] [get_bd_pins axi_smc/aresetn]
connect_bd_intf_net [get_bd_intf_pins xdma_0/M_AXI]         [get_bd_intf_pins axi_smc_xdma/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins axi_smc_xdma/M00_AXI] [get_bd_intf_pins axi_smc/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins fwe_qsfp_0/m_axi]     [get_bd_intf_pins axi_smc/S02_AXI]

# 3b. Multiplex axi_smc_1/M05_AXI (host BAR0 + 0x6000) and fwe_qsfp_0/m_axil (remote 100G peer)
#     into fwe_0/s_axil on a pure single-clock 333.25 MHz ui_clk SmartConnect.
delete_bd_objs [get_bd_intf_nets -of_objects [get_bd_intf_pins fwe_0/s_axil]]
create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 axi_smc_fwe_lite
set_property -dict [list CONFIG.NUM_SI 2 CONFIG.NUM_MI 1 CONFIG.NUM_CLKS 1] [get_bd_cells axi_smc_fwe_lite]
connect_bd_net [get_bd_pins ddr4_0/c0_ddr4_ui_clk]              [get_bd_pins axi_smc_fwe_lite/aclk]
connect_bd_net [get_bd_pins rst_ddr4_0_333M/peripheral_aresetn] [get_bd_pins axi_smc_fwe_lite/aresetn]
connect_bd_intf_net [get_bd_intf_pins axi_smc_1/M05_AXI]        [get_bd_intf_pins axi_smc_fwe_lite/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins fwe_qsfp_0/m_axil]        [get_bd_intf_pins axi_smc_fwe_lite/S01_AXI]
connect_bd_intf_net [get_bd_intf_pins axi_smc_fwe_lite/M00_AXI] [get_bd_intf_pins fwe_0/s_axil]

set ddr4_seg [get_bd_addr_segs ddr4_0/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK]
set uram_seg_b [get_bd_addr_segs -of_objects [get_bd_intf_pins fwe_uram_0/s_axi_b]]
set fwe_seg  [get_bd_addr_segs -of_objects [get_bd_intf_pins fwe_0/s_axil]]
set qsfp_seg [get_bd_addr_segs -of_objects [get_bd_intf_pins fwe_qsfp_0/s_axil]]

assign_bd_address -offset 0x00005000 -range 0x00001000 \
    -target_address_space [get_bd_addr_spaces xdma_0/M_AXI_LITE] $qsfp_seg -force
assign_bd_address -offset 0x00006000 -range 0x00002000 \
    -target_address_space [get_bd_addr_spaces xdma_0/M_AXI_LITE] $fwe_seg -force
assign_bd_address -offset 0x00006000 -range 0x00002000 \
    -target_address_space [get_bd_addr_spaces fwe_qsfp_0/m_axil] $fwe_seg -force

assign_bd_address -offset 0x00000000 -range 0x80000000 \
    -target_address_space [get_bd_addr_spaces xdma_0/M_AXI] $ddr4_seg -force
assign_bd_address -offset 0x80000000 -range 0x00200000 \
    -target_address_space [get_bd_addr_spaces xdma_0/M_AXI] $uram_seg_b -force
assign_bd_address -offset 0x00000000 -range 0x80000000 \
    -target_address_space [get_bd_addr_spaces fwe_qsfp_0/m_axi] $ddr4_seg -force
assign_bd_address -offset 0x80000000 -range 0x00200000 \
    -target_address_space [get_bd_addr_spaces fwe_qsfp_0/m_axi] $uram_seg_b -force

validate_bd_design
foreach intf {s_axil m_axi m_axil} {
    set cd [get_property CONFIG.CLK_DOMAIN [get_bd_intf_pins fwe_qsfp_0/$intf]]
    set hz [get_property CONFIG.FREQ_HZ    [get_bd_intf_pins fwe_qsfp_0/$intf]]
    puts "BUILDNOTE fwe_qsfp_0/$intf CLK_DOMAIN=$cd FREQ_HZ=$hz"
    if {$hz != 333250000 || ![string match "*ddr4_0*ui_clk*" $cd]} {
        error "fwe_qsfp_0/$intf clock domain mismatch: CLK_DOMAIN=$cd FREQ_HZ=$hz"
    }
}
save_bd_design

foreach sp [list [get_bd_addr_spaces xdma_0/M_AXI_LITE] \
                 [get_bd_addr_spaces xdma_0/M_AXI] \
                 [get_bd_addr_spaces xdma_0/M_AXI_BYPASS] \
                 [get_bd_addr_spaces fwe_0/m_axi] \
                 [get_bd_addr_spaces fwe_qsfp_0/m_axi] \
                 [get_bd_addr_spaces fwe_qsfp_0/m_axil]] {
    foreach s [get_bd_addr_segs -of_objects $sp] {
        puts "BUILDNOTE MAP $sp [get_property OFFSET $s] [get_property RANGE $s] $s"
    }
}
puts "BUILDNOTE M7_QSFP_100G_VALIDATE_OK"

# Regenerate BD output products; verify all 4 MIG patches remain intact
config_ip_cache -disable_cache
generate_target all [get_files XCKU5P_SINGLE_QSFP_dma_ddr4.bd]

set pdir [get_property DIRECTORY [current_project]]
set mig_mc  [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/controller/ddr4_v2_2_mc.sv]
set mig_mem [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/ip_top/*_ddr4_0_0_ddr4_mem_intfc.sv]
set mig_top [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/ip_top/*_ddr4_0_0_ddr4.sv]
set gen     [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/axi/ddr4_v2_2_axi_r_channel.sv]

ensure_patched [lindex $mig_mc 0] "fwe_mc_dbg_r" {
  "assign dbg_out = {24'b0, calDone, dbg_refSt\[3:0\], dbg_sre_sm_ps\[2:0\]};"
  "reg \[23:0\] fwe_mc_dbg_r;\nalways @(posedge clk) fwe_mc_dbg_r <= {cas_fifo_full\[3:0\], txn_fifo_full\[3:0\], (|rdReq) & ~winRead, |preReq, |actReq, win_group_cas\[0\], preIss, winAct, winRead & ~tranSentC, rdCAS, per_cas_block_req | (|per_rd_req_vec), refReq, |cas_fifo_full, |txn_fifo_full, grAccept\[3:0\] & {4{useAdr}}};\nassign dbg_out = {8'b0, fwe_mc_dbg_r};"
} "MIG mc tap"
ensure_patched [lindex $mig_mem 0] "= dbg_out_mc;" {
  "assign dbg_out           = dbg_out_phy | dbg_out_mc;"
  "assign dbg_out           = dbg_out_mc;"
} "MIG mem_intfc tap"
ensure_patched [lindex $mig_top 0] "fwe_mig_dbg_r" {
  "assign c0_ddr4_ui_clk = c0_div_clk;"
  "assign c0_ddr4_ui_clk = c0_div_clk;\n  wire \[31:0\] fwe_dbg_mc;"
  ".dbg_out               (),"
  ".dbg_out               (fwe_dbg_mc),"
  ".dbg_bus               (dbg_bus),"
  ".dbg_bus               (),"
  "    assign c0_ddr4_fi_xor_wrdata      = {DQ_WIDTH{1'b0}};"
  "    assign c0_ddr4_fi_xor_wrdata      = {DQ_WIDTH{1'b0}};\n    reg \[39:0\] fwe_mig_dbg_r;\n    always @(posedge c0_div_clk) fwe_mig_dbg_r <= {8'hA5, fwe_dbg_mc\[23:0\], c0_ddr4_s_axi_arready, c0_ddr4_s_axi_arvalid, c0_ddr4_app_rd_data_valid, c0_ddr4_app_en & c0_ddr4_app_rdy & (c0_ddr4_app_cmd == 3'b001), c0_ddr4_app_cmd == 3'b001, c0_ddr4_app_rdy, c0_ddr4_app_en, 1'b1};\n    assign dbg_bus = {472'd0, fwe_mig_dbg_r};"
} "MIG top tap"
ensure_patched [lindex $gen 0] "localparam P_DEPTH = 62;" {
  "localparam P_DEPTH = 30;" "localparam P_DEPTH = 62;"
  "localparam P_AWIDTH = 5;" "localparam P_AWIDTH = 6;"
  "localparam P_D_DEPTH  = (C_MC_BURST_LEN == 2)? 64 : 32;" "localparam P_D_DEPTH  = (C_MC_BURST_LEN == 2)? 64 : 64;"
  "localparam P_D_AWIDTH = (C_MC_BURST_LEN == 2)? 6: 5;" "localparam P_D_AWIDTH = (C_MC_BURST_LEN == 2)? 6: 6;"
} "MIG r_channel"

# 4. Create Vivado BASIC-licensed project-level IPs: gtwiz_qsfp28_100g & vio_qsfp_0
create_ip -name gtwizard_ultrascale -vendor xilinx.com -library ip -version 1.7 -module_name gtwiz_qsfp28_100g
set_property -dict [list \
    CONFIG.CHANNEL_ENABLE {X0Y12 X0Y13 X0Y14 X0Y15} \
    CONFIG.TX_MASTER_CHANNEL {X0Y12} \
    CONFIG.RX_MASTER_CHANNEL {X0Y12} \
    CONFIG.TX_LINE_RATE {25.78125} \
    CONFIG.RX_LINE_RATE {25.78125} \
    CONFIG.TX_PLL_TYPE {QPLL0} \
    CONFIG.RX_PLL_TYPE {QPLL0} \
    CONFIG.TX_REFCLK_FREQUENCY {156.25} \
    CONFIG.RX_REFCLK_FREQUENCY {156.25} \
    CONFIG.TX_QPLL_FRACN_NUMERATOR {8388608} \
    CONFIG.RX_QPLL_FRACN_NUMERATOR {8388608} \
    CONFIG.TX_DATA_ENCODING {64B66B_ASYNC} \
    CONFIG.RX_DATA_DECODING {64B66B_ASYNC} \
    CONFIG.TX_USER_DATA_WIDTH {64} \
    CONFIG.TX_INT_DATA_WIDTH {64} \
    CONFIG.RX_USER_DATA_WIDTH {64} \
    CONFIG.RX_INT_DATA_WIDTH {64} \
    CONFIG.TX_REFCLK_SOURCE {X0Y12 clk0 X0Y13 clk0 X0Y14 clk0 X0Y15 clk0} \
    CONFIG.RX_REFCLK_SOURCE {X0Y12 clk0 X0Y13 clk0 X0Y14 clk0 X0Y15 clk0} \
    CONFIG.FREERUN_FREQUENCY {78.125} \
    CONFIG.LOCATE_COMMON {CORE} \
    CONFIG.LOCATE_RESET_CONTROLLER {CORE} \
    CONFIG.LOCATE_TX_USER_CLOCKING {CORE} \
    CONFIG.LOCATE_RX_USER_CLOCKING {CORE} \
    CONFIG.LOCATE_USER_DATA_WIDTH_SIZING {CORE} \
    CONFIG.ENABLE_OPTIONAL_PORTS {loopback_in txpolarity_in rxpolarity_in txprbssel_in rxprbssel_in rxprbserr_out rxprbscntreset_in rxcdrlock_out qpll0lock_out} \
] [get_ips gtwiz_qsfp28_100g]
generate_target all [get_files gtwiz_qsfp28_100g.xci]
catch { create_ip_run [get_files -of_objects [get_fileset sources_1] [get_files gtwiz_qsfp28_100g.xci]] }

create_ip -name vio -vendor xilinx.com -library ip -version 3.0 -module_name vio_qsfp_0
set_property -dict [list \
    CONFIG.C_NUM_PROBE_IN    {10} \
    CONFIG.C_NUM_PROBE_OUT   {1} \
    CONFIG.C_PROBE_IN0_WIDTH {32} \
    CONFIG.C_PROBE_IN1_WIDTH {32} \
    CONFIG.C_PROBE_IN2_WIDTH {32} \
    CONFIG.C_PROBE_IN3_WIDTH {32} \
    CONFIG.C_PROBE_IN4_WIDTH {32} \
    CONFIG.C_PROBE_IN5_WIDTH {32} \
    CONFIG.C_PROBE_IN6_WIDTH {32} \
    CONFIG.C_PROBE_IN7_WIDTH {32} \
    CONFIG.C_PROBE_IN8_WIDTH {32} \
    CONFIG.C_PROBE_IN9_WIDTH {32} \
    CONFIG.C_PROBE_OUT0_WIDTH {32} \
    CONFIG.C_PROBE_OUT0_INIT_VAL {0x00000000} \
] [get_ips vio_qsfp_0]
generate_target all [get_files vio_qsfp_0.xci]
catch { create_ip_run [get_files -of_objects [get_fileset sources_1] [get_files vio_qsfp_0.xci]] }

# 5. Add m7_qsfp_100g_top.v and set as synthesis/implementation top
add_files -norecurse -fileset sources_1 [file normalize "$m7_repo/hw/shell/m7_qsfp_100g_top.v"]
set_property top m7_qsfp_100g_top [get_filesets sources_1]
update_compile_order -fileset sources_1

puts "BUILDNOTE M7_TOP_AND_IPS_READY (m7_mode=$m7_mode)"

if {$m7_mode eq "validate"} {
    puts "BUILDNOTE DONE (m7_qsfp_100g validate only)"
    return
}

foreach r [get_runs] { catch {set_property AUTO_INCREMENTAL_CHECKPOINT 0 $r} }
set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.IS_ENABLED true [get_runs impl_1]
launch_runs impl_1 -to_step write_bitstream -jobs $m7_jobs
wait_on_run impl_1
set status [get_property STATUS [get_runs impl_1]]
puts "BUILDNOTE IMPL_STATUS=$status"
if {[get_property PROGRESS [get_runs impl_1]] ne "100%" || ![string match "*write_bitstream Complete*" $status]} {
    puts "BUILDNOTE IMPL_FAIL"
    error "implementation did not complete: $status"
}

open_run impl_1

proc check_patch_kept {path needle vds_list label} {
    set f [open $path r]
    set txt [read $f]
    close $f
    set kept [expr {[string first $needle $txt] >= 0}]
    set read_by ""
    foreach {vname vtxt} $vds_list {
        if {[string first $path $vtxt] >= 0} { set read_by $vname }
    }
    puts "BUILDNOTE $label after synthesis: patch kept=$kept, read by [expr {$read_by eq "" ? "(not found)" : $read_by}]"
    if {!$kept || $read_by eq ""} {
        puts "BUILDNOTE MIGFIX_LOST"
        error "$label patch did not reach synthesis ($path)"
    }
}
set vds_list {}
foreach lg [glob -nocomplain $pdir/*.runs/*ddr4_0_0_synth_1/*.vds] {
    set fh [open $lg r]
    lappend vds_list [file tail $lg] [read $fh]
    close $fh
}
check_patch_kept [lindex $mig_mc 0]  "fwe_mc_dbg_r"             $vds_list "MIG mc tap"
check_patch_kept [lindex $mig_mem 0] "= dbg_out_mc;"            $vds_list "MIG mem_intfc tap"
check_patch_kept [lindex $mig_top 0] "fwe_mig_dbg_r"            $vds_list "MIG top tap"
check_patch_kept [lindex $gen 0]     "localparam P_DEPTH = 62;" $vds_list "MIG r_channel"

file mkdir reports
report_timing_summary -file reports/timing_summary.rpt
report_utilization -file reports/utilization.rpt
report_utilization -hierarchical -file reports/util_hier.rpt
write_debug_probes -force reports/m7_qsfp_100g.ltx

set wns [get_property SLACK [get_timing_paths -delay_type max]]
set whs [get_property SLACK [get_timing_paths -delay_type min]]
set uram_cells [llength [get_cells -hierarchical -filter {PRIMITIVE_TYPE =~ BLOCKRAM.URAM.*}]]
puts "BUILDNOTE WNS=$wns WHS=$whs URAM_CELLS=$uram_cells"

set impl_dir [get_property DIRECTORY [get_runs impl_1]]
set bits [glob -nocomplain $impl_dir/*.bit]
if {$wns eq "" || $whs eq "" || $wns < 0 || $whs < 0 || $uram_cells != 64} {
    set root [file normalize $impl_dir/../../..]
    foreach b $bits {
        foreach c [list $b $root/[file tail $b]] {
            if {[file exists $c]} {
                file rename -force $c $c.timing_fail
                puts "BUILDNOTE QUARANTINED $c.timing_fail"
            }
        }
    }
    puts "BUILDNOTE TIMING_OR_URAM_FAIL (WNS=$wns WHS=$whs URAM_CELLS=$uram_cells)"
    error "timing or URAM count check failed (WNS=$wns WHS=$whs URAM_CELLS=$uram_cells)"
}

set main_bit [lindex $bits 0]
file copy -force $main_bit reports/m7_qsfp_100g.bit
write_cfgmem -force -format mcs -interface SPIx4 -size 16 \
    -loadbit "up 0x00000000 reports/m7_qsfp_100g.bit" \
    -file reports/m7_qsfp_100g.mcs
write_cfgmem -force -format bin -interface SPIx4 -size 16 \
    -loadbit "up 0x00000000 reports/m7_qsfp_100g.bit" \
    -file reports/m7_qsfp_100g.bin
puts "BUILDNOTE TIMING_OK"
puts "BUILDNOTE DONE (m7_qsfp_100g)"
