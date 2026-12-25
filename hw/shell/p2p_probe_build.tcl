# SPDX-License-Identifier: GPL-3.0-only
#
# M5 U1 probe build: standard M4 shell (validate mode) + the fwe_p2p_probe cell wired to the XDMA's
# H2C channel 0 descriptor-bypass interface, so the FPGA engine itself (not the host) issues one
# memory-read TLP batch at a peer device's BAR. Docs: docs/m5-nvme-weight-store-feasibility.md U1.
# Usage: vivado -mode batch -nojournal -source p2p_probe_build.tcl -tclargs <fpga_sio> <repo> <jobs> validate
set sio  [file normalize [lindex $argv 0]]
set repo [file normalize [lindex $argv 1]]
set jobs [expr {[llength $argv] > 2 ? [lindex $argv 2] : 2}]

source $repo/hw/shell/build_fwe.tcl
if {$mode ne "validate"} { error "p2p_probe_build.tcl requires build_fwe.tcl to run in validate mode" }

# ---- IP changes first, then revalidate so the new pins exist ----
# dsc_bypass_rd is a per-channel hex mask; bit0 = H2C channel 0 descriptor bypass
set_property CONFIG.dsc_bypass_rd 0001 [get_bd_cells xdma_0]
set_property CONFIG.NUM_MI 7 [get_bd_cells axi_smc_1]
validate_bd_design

# ---- probe cell on the BAR0 AXI-Lite fabric ----
create_bd_cell -type module -reference fwe_p2p_probe fwe_probe_0
connect_bd_net [get_bd_pins xdma_0/axi_aclk]    [get_bd_pins fwe_probe_0/aclk]
connect_bd_net [get_bd_pins xdma_0/axi_aresetn] [get_bd_pins fwe_probe_0/aresetn]
connect_bd_net [get_bd_pins xdma_0/h2c_dsc_byp_load_0]     [get_bd_pins fwe_probe_0/h2c_dsc_byp_load]
connect_bd_net [get_bd_pins xdma_0/h2c_dsc_byp_ready_0]    [get_bd_pins fwe_probe_0/h2c_dsc_byp_ready]
connect_bd_net [get_bd_pins xdma_0/h2c_dsc_byp_src_addr_0] [get_bd_pins fwe_probe_0/h2c_dsc_byp_src_addr]
connect_bd_net [get_bd_pins xdma_0/h2c_dsc_byp_dst_addr_0] [get_bd_pins fwe_probe_0/h2c_dsc_byp_dst_addr]
connect_bd_net [get_bd_pins xdma_0/h2c_dsc_byp_len_0]      [get_bd_pins fwe_probe_0/h2c_dsc_byp_len]
connect_bd_net [get_bd_pins xdma_0/h2c_dsc_byp_ctl_0]      [get_bd_pins fwe_probe_0/h2c_dsc_byp_ctl]
connect_bd_intf_net [get_bd_intf_pins axi_smc_1/M06_AXI] [get_bd_intf_pins fwe_probe_0/s_axi]
validate_bd_design
save_bd_design
set lite [get_bd_addr_spaces xdma_0/M_AXI_LITE]
assign_bd_address -offset 0x00007000 -range 0x00001000 -target_address_space $lite \
    [get_bd_addr_segs fwe_probe_0/s_axi/reg0] -force
puts "BUILDNOTE PROBE_CELLS_OK"

generate_target all [get_files XCKU5P_SINGLE_QSFP_dma_ddr4.bd]

foreach r {synth_1 impl_1} { catch {set_property AUTO_INCREMENTAL_CHECKPOINT 0 [get_runs $r]} }
launch_runs impl_1 -to_step write_bitstream -jobs $jobs
wait_on_run impl_1
set status [get_property STATUS [get_runs impl_1]]
puts "BUILDNOTE IMPL_STATUS=$status"
if {[get_property PROGRESS [get_runs impl_1]] ne "100%" || ![string match "*write_bitstream Complete*" $status]} {
    puts "BUILDNOTE IMPL_FAIL"
    error "implementation did not complete: $status"
}
file mkdir reports
set bit [glob */*.runs/impl_1/*.bit]
file copy -force $bit reports/p2p_probe.bit
report_utilization -file reports/utilization.rpt
report_timing_summary -file reports/timing_summary.rpt
puts "BUILDNOTE DONE (p2p_probe) bit=$bit"
