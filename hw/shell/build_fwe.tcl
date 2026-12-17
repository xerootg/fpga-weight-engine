# SPDX-License-Identifier: GPL-3.0-only
#
# Build the XDMA + DDR4 shell (Chester-Gillon/fpga_sio XCKU5P_SINGLE_QSFP_dma_ddr4) with the engine added
# (docs/m1-hw-integration.md section 6).
# Usage, from an empty build directory:
#   vivado -mode batch -nojournal -source <repo>/hw/shell/build_fwe.tcl \
#          -tclargs <fpga_sio checkout> <repo> [jobs] [full|validate] [burst]
# validate: create the project, edit and validate the block design, print the address map, stop (no synthesis).
# full:     the same, then synthesis, implementation and bitstream. The default 1 job stays under a 27 GB cap;
#           with 2 the DDR4 and XDMA IP syntheses can run together (up to 7 processes each) and exceed it.
# burst:    the engine's read burst in beats (fwe_axi_wrap BURST, 1..128), default 64.
set sio  [file normalize [lindex $argv 0]]
set repo [file normalize [lindex $argv 1]]
set jobs [expr {[llength $argv] > 2 ? [lindex $argv 2] : 1}]
set mode [expr {[llength $argv] > 3 ? [lindex $argv 3] : "full"}]
set burst [expr {[llength $argv] > 4 ? [lindex $argv 4] : 64}]
if {$mode ni {full validate}} { error "mode must be full or validate" }
if {![string is integer -strict $burst] || $burst < 1 || $burst > 128} { error "burst must be 1..128" }

set origin_dir $sio/fpga_tests/XCKU5P_SINGLE_QSFP_dma_ddr4
set ::origin_dir_loc $origin_dir
source $origin_dir/create_project.tcl

# Engine sources (hw/rtl only; benches live in hw/sim). The module reference top is Verilog, the rest SV.
set srcs [lsort [concat [glob $repo/hw/rtl/*.sv] [glob $repo/hw/rtl/*.v]]]
add_files -norecurse -fileset sources_1 $srcs
set_property file_type SystemVerilog [get_files -of_objects [get_filesets sources_1] -filter {NAME =~ *.sv}]
update_compile_order -fileset sources_1

open_bd_design [get_files XCKU5P_SINGLE_QSFP_dma_ddr4.bd]
# DDR4-2666: TimePeriod and InputClockPeriod in ONE call (TimePeriod alone moves the reference clock to 70 MHz
# and calibration fails).
set_property -dict [list CONFIG.C0.DDR4_TimePeriod 750 CONFIG.C0.DDR4_InputClockPeriod 10000] [get_bd_cells ddr4_0]
set tp  [get_property CONFIG.C0.DDR4_TimePeriod [get_bd_cells ddr4_0]]
set icp [get_property CONFIG.C0.DDR4_InputClockPeriod [get_bd_cells ddr4_0]]
puts "BUILDNOTE TimePeriod=$tp InputClockPeriod=$icp"
if {$tp != 750 || $icp != 10000} {
  error "MIG settings did not stick (TimePeriod=$tp InputClockPeriod=$icp, want 750 and 10000): stop before a build that cannot calibrate"
}

# Second master port on the DDR SmartConnect; sixth AXI-Lite slave on a third clock (ui_clk).
set_property CONFIG.NUM_SI 2 [get_bd_cells axi_smc]
set_property -dict [list CONFIG.NUM_MI 6 CONFIG.NUM_CLKS 3] [get_bd_cells axi_smc_1]

create_bd_cell -type module -reference fwe_axi_wrap fwe_0
set_property CONFIG.BURST $burst [get_bd_cells fwe_0]
puts "BUILDNOTE fwe_0 BURST=[get_property CONFIG.BURST [get_bd_cells fwe_0]]"
connect_bd_net [get_bd_pins ddr4_0/c0_ddr4_ui_clk] [get_bd_pins fwe_0/clk] [get_bd_pins axi_smc_1/aclk2]
connect_bd_net [get_bd_pins rst_ddr4_0_333M/peripheral_aresetn] [get_bd_pins fwe_0/aresetn]
connect_bd_intf_net [get_bd_intf_pins fwe_0/m_axi] [get_bd_intf_pins axi_smc/S01_AXI]
connect_bd_intf_net [get_bd_intf_pins axi_smc_1/M05_AXI] [get_bd_intf_pins fwe_0/s_axil]

# Addresses: GPIO 1 (DDR4 reset/status) shrinks to 4 KiB at the same base; the engine takes 0x6000, 8 KiB.
set lite [get_bd_addr_spaces xdma_0/M_AXI_LITE]
assign_bd_address -offset 0x00004000 -range 0x00001000 -target_address_space $lite \
    [get_bd_addr_segs axi_gpio_1/S_AXI/Reg] -force
set fwe_seg [get_bd_addr_segs -of_objects [get_bd_intf_pins fwe_0/s_axil]]
puts "BUILDNOTE fwe_0 s_axil segment: $fwe_seg"
assign_bd_address -offset 0x00006000 -range 0x00002000 -target_address_space $lite $fwe_seg -force
assign_bd_address -offset 0x00000000 -range 0x80000000 -target_address_space [get_bd_addr_spaces fwe_0/m_axi] \
    [get_bd_addr_segs ddr4_0/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK] -force
foreach sp [list $lite [get_bd_addr_spaces xdma_0/M_AXI] [get_bd_addr_spaces fwe_0/m_axi]] {
  foreach s [get_bd_addr_segs -of_objects $sp] {
    puts "BUILDNOTE MAP $sp [get_property OFFSET $s] [get_property RANGE $s] $s"
  }
}
validate_bd_design
foreach p {NUM_READ_OUTSTANDING NUM_WRITE_OUTSTANDING MAX_BURST_LENGTH FREQ_HZ CLK_DOMAIN} {
  puts "BUILDNOTE fwe_0/m_axi $p=[get_property CONFIG.$p [get_bd_intf_pins fwe_0/m_axi]] s_axil $p=[get_property CONFIG.$p [get_bd_intf_pins fwe_0/s_axil]]"
}
save_bd_design
puts "BUILDNOTE VALIDATE_OK"
if {$mode eq "validate"} {
  puts "BUILDNOTE DONE (validate only)"
  return
}

foreach r {synth_1 impl_1} { catch {set_property AUTO_INCREMENTAL_CHECKPOINT 0 [get_runs $r]} }
launch_runs impl_1 -to_step write_bitstream -jobs $jobs
wait_on_run impl_1
set status [get_property STATUS [get_runs impl_1]]
puts "BUILDNOTE IMPL_STATUS=$status"
if {[get_property PROGRESS [get_runs impl_1]] ne "100%" || ![string match "*write_bitstream Complete*" $status]} {
  puts "BUILDNOTE IMPL_FAIL"
  error "implementation did not complete: $status"
}
open_run impl_1
report_timing_summary -file timing.rpt
report_utilization -hierarchical -file util_hier.rpt
report_utilization -file util.rpt
set wns [get_property SLACK [get_timing_paths -delay_type max]]
set whs [get_property SLACK [get_timing_paths -delay_type min]]
puts "BUILDNOTE WNS=$wns WHS=$whs"
# A timing-failed bitstream gives flaky results instead of a clean stop: rename it so the reload recipe cannot
# pick it up by accident. fpga_sio's write_bitstream tcl.post hook (copy_bitstream_mask_and_debug_probes.tcl)
# has already copied it three directories up from the run directory, so quarantine that copy too.
set impl_dir [get_property DIRECTORY [get_runs impl_1]]
set bits [glob -nocomplain $impl_dir/*.bit]
if {$wns eq "" || $whs eq "" || $wns < 0 || $whs < 0} {
  set root [file normalize $impl_dir/../../..]
  foreach b $bits {
    foreach c [list $b $root/[file tail $b]] {
      if {[file exists $c]} {
        file rename -force $c $c.timing_fail
        puts "BUILDNOTE QUARANTINED $c.timing_fail"
      }
    }
  }
  puts "BUILDNOTE TIMING_FAIL"
  error "timing not met (WNS=$wns WHS=$whs): bitstreams renamed to *.bit.timing_fail"
} else {
  foreach b $bits { puts "BUILDNOTE BIT $b" }
  puts "BUILDNOTE TIMING_OK"
}
puts "BUILDNOTE DONE"
