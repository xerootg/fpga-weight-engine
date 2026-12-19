# SPDX-License-Identifier: GPL-3.0-only
#
# Build the XDMA + DDR4 shell (Chester-Gillon/fpga_sio XCKU5P_SINGLE_QSFP_dma_ddr4) with the engine added
# (docs/m1-hw-integration.md section 6).
# Usage, from an empty build directory:
#   vivado -mode batch -nojournal -source <repo>/hw/shell/build_fwe.tcl \
#          -tclargs <fpga_sio checkout> <repo> [jobs] [full|validate] [burst] [migfix]
# validate: create the project, edit and validate the block design, print the address map, generate BD output
#           products (`generate_target all`), verify the exact-match MIG RTL patches (`patch_exact`), and stop
#           before synthesis.
# full:     the same, then synthesis, implementation and bitstream. The default 1 job stays under a 27 GB cap;
#           with 2 the DDR4 and XDMA IP syntheses can run together (up to 7 processes each) and exceed it.
# burst:    the engine's read burst in beats (fwe_axi_wrap BURST, 1..128), default 64.
# migfix:   on (default) or off. On lifts the MIG's read-outstanding caps (docs/m3-pipelined-engine.md):
#           ordering Strict (the UI read buffer no longer caps reads at 32) and a 62-entry read transaction
#           FIFO in the MIG's AXI shim (generated with 30, which caps reads in flight at 29 beats and the
#           stream at 29 / loop latency = 0.72 beats per cycle). The read-only `dbg_bus` diagnostic tap patches
#           always apply (both `on` and `off`) so BAR0 MIG counters are comparable across modes. All generated
#           files are patched with `patch_exact`, which stops the build if the generated IP text changed.
set sio  [file normalize [lindex $argv 0]]
set repo [file normalize [lindex $argv 1]]
set jobs [expr {[llength $argv] > 2 ? [lindex $argv 2] : 1}]
set mode [expr {[llength $argv] > 3 ? [lindex $argv 3] : "full"}]
set burst [expr {[llength $argv] > 4 ? [lindex $argv 4] : 64}]
set migfix [expr {[llength $argv] > 5 ? [lindex $argv 5] : "on"}]
if {$mode ni {full validate}} { error "mode must be full or validate" }
if {$migfix ni {on off}} { error "migfix must be on or off" }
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
if {$migfix eq "on"} {
  set_property CONFIG.C0.DDR4_Ordering Strict [get_bd_cells ddr4_0]
}
puts "BUILDNOTE MIG Ordering=[get_property CONFIG.C0.DDR4_Ordering [get_bd_cells ddr4_0]] migfix=$migfix"

# Second master port on the DDR SmartConnect; sixth AXI-Lite slave on a third clock (ui_clk).
# Make ddr4_0/c0_ddr4_ui_clk (333.25 MHz) axi_smc's primary clock (aclk = swbd_aclk) so its
# 256-bit internal switchboard runs synchronously with fwe_0 (S01_AXI) and ddr4_0 (M00_AXI) at
# 10.66 GB/s with zero async CDCs on the engine-to-DDR4 path, instead of crossing
# 333.25 -> 250 -> 333.25 MHz through a 250 MHz (8.00 GB/s) switchboard. Only S00_AXI (xdma_0,
# 250 MHz) crosses aclk1 <-> aclk. Reset axi_smc whenever either PCIe/XDMA or DDR4 resets.
set_property CONFIG.NUM_SI 2 [get_bd_cells axi_smc]
disconnect_bd_net [get_bd_nets -of_objects [get_bd_pins axi_smc/aclk]]    [get_bd_pins axi_smc/aclk]
disconnect_bd_net [get_bd_nets -of_objects [get_bd_pins axi_smc/aclk1]]   [get_bd_pins axi_smc/aclk1]
disconnect_bd_net [get_bd_nets -of_objects [get_bd_pins axi_smc/aresetn]] [get_bd_pins axi_smc/aresetn]
create_bd_cell -type inline_hdl -vlnv xilinx.com:inline_hdl:ilvector_logic:1.0 axi_smc_rst_and
set_property -dict [list CONFIG.C_OPERATION {and} CONFIG.C_SIZE {1}] [get_bd_cells axi_smc_rst_and]
connect_bd_net [get_bd_pins xdma_0/axi_aresetn]                 [get_bd_pins axi_smc_rst_and/Op1]
connect_bd_net [get_bd_pins rst_ddr4_0_333M/peripheral_aresetn] [get_bd_pins axi_smc_rst_and/Op2]
connect_bd_net [get_bd_pins axi_smc_rst_and/Res]                [get_bd_pins axi_smc/aresetn]
connect_bd_net [get_bd_pins ddr4_0/c0_ddr4_ui_clk]              [get_bd_pins axi_smc/aclk]
connect_bd_net [get_bd_pins xdma_0/axi_aclk]                    [get_bd_pins axi_smc/aclk1]
set_property -dict [list CONFIG.NUM_MI 6 CONFIG.NUM_CLKS 3] [get_bd_cells axi_smc_1]

create_bd_cell -type module -reference fwe_axi_wrap fwe_0
set_property CONFIG.BURST $burst [get_bd_cells fwe_0]
puts "BUILDNOTE fwe_0 BURST=[get_property CONFIG.BURST [get_bd_cells fwe_0]]"
connect_bd_net [get_bd_pins ddr4_0/c0_ddr4_ui_clk] [get_bd_pins fwe_0/clk] [get_bd_pins axi_smc_1/aclk2]
connect_bd_net [get_bd_pins rst_ddr4_0_333M/peripheral_aresetn] [get_bd_pins fwe_0/aresetn]
connect_bd_net [get_bd_pins ddr4_0/dbg_bus] [get_bd_pins fwe_0/mig_dbg]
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

proc patch_exact {path edits label} {
  set f [open $path r]
  set txt [read $f]
  close $f
  foreach {from to} $edits {
    set i [string first $from $txt]
    if {$i < 0 || [string first $from $txt [expr {$i + 1}]] >= 0} {
      error "$label: '$from' not found exactly once in $path: generated IP changed, stop"
    }
    set txt [string replace $txt $i [expr {$i + [string length $from] - 1}] $to]
  }
  set f [open $path w]
  puts -nonewline $f $txt
  close $f
  puts "BUILDNOTE $label patched: $path"
}

# Generate BD output products with IP cache off so generated MIG RTL edits reach OOC synthesis.
config_ip_cache -disable_cache
generate_target all [get_files XCKU5P_SINGLE_QSFP_dma_ddr4.bd]
set pdir [get_property DIRECTORY [current_project]]

# Export registered UI + MC diagnostic pulses on ddr4_0/dbg_bus[39:0] (same c0_div_clk domain as fwe_0).
set mig_mc   [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/controller/ddr4_v2_2_mc.sv]
set mig_mem  [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/ip_top/*_ddr4_0_0_ddr4_mem_intfc.sv]
set mig_top  [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/ip_top/*_ddr4_0_0_ddr4.sv]
if {[llength $mig_mc] != 1 || [llength $mig_mem] != 1 || [llength $mig_top] != 1} {
  error "MIG tap sources not found uniquely: mc=$mig_mc mem=$mig_mem top=$mig_top"
}
patch_exact [lindex $mig_mc 0] {
  "assign dbg_out = {24'b0, calDone, dbg_refSt\[3:0\], dbg_sre_sm_ps\[2:0\]};"
  "reg \[23:0\] fwe_mc_dbg_r;\nalways @(posedge clk) fwe_mc_dbg_r <= {cas_fifo_full\[3:0\], txn_fifo_full\[3:0\], (|rdReq) & ~winRead, |preReq, |actReq, win_group_cas\[0\], preIss, winAct, winRead & ~tranSentC, rdCAS, per_cas_block_req | (|per_rd_req_vec), refReq, |cas_fifo_full, |txn_fifo_full, grAccept\[3:0\] & {4{useAdr}}};\nassign dbg_out = {8'b0, fwe_mc_dbg_r};"
} "MIG mc tap"
patch_exact [lindex $mig_mem 0] {
  "assign dbg_out           = dbg_out_phy | dbg_out_mc;"
  "assign dbg_out           = dbg_out_mc;"
} "MIG mem_intfc tap"
patch_exact [lindex $mig_top 0] {
  "assign c0_ddr4_ui_clk = c0_div_clk;"
  "assign c0_ddr4_ui_clk = c0_div_clk;\n  wire \[31:0\] fwe_dbg_mc;"
  ".dbg_out               (),"
  ".dbg_out               (fwe_dbg_mc),"
  ".dbg_bus               (dbg_bus),"
  ".dbg_bus               (),"
  "    assign c0_ddr4_fi_xor_wrdata      = {DQ_WIDTH{1'b0}};"
  "    assign c0_ddr4_fi_xor_wrdata      = {DQ_WIDTH{1'b0}};\n    reg \[39:0\] fwe_mig_dbg_r;\n    always @(posedge c0_div_clk) fwe_mig_dbg_r <= {8'hA5, fwe_dbg_mc\[23:0\], c0_ddr4_s_axi_arready, c0_ddr4_s_axi_arvalid, c0_ddr4_app_rd_data_valid, c0_ddr4_app_en & c0_ddr4_app_rdy & (c0_ddr4_app_cmd == 3'b001), c0_ddr4_app_cmd == 3'b001, c0_ddr4_app_rdy, c0_ddr4_app_en, 1'b1};\n    assign dbg_bus = {472'd0, fwe_mig_dbg_r};"
} "MIG top tap"

# MIG AXI shim: deepen the read transaction FIFO (P_DEPTH 30 -> 62) and the read data FIFO (32 -> 64) so up to
# 61 reads can be in flight between the shim and the controller.
if {$migfix eq "on"} {
  set gen [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/axi/ddr4_v2_2_axi_r_channel.sv]
  if {[llength $gen] != 1} { error "MIG r_channel source not found exactly once: $gen" }
  # The data FIFO edit sizes the 4:1 case (C_MC_BURST_LEN 1, what UltraScale DDR4 uses). A 2:1 MIG would need
  # 128 entries for 62 commands in flight; this board never builds one.
  patch_exact [lindex $gen 0] {
    "localparam P_DEPTH = 30;" "localparam P_DEPTH = 62;"
    "localparam P_AWIDTH = 5;" "localparam P_AWIDTH = 6;"
    "localparam P_D_DEPTH  = (C_MC_BURST_LEN == 2)? 64 : 32;" "localparam P_D_DEPTH  = (C_MC_BURST_LEN == 2)? 64 : 64;"
    "localparam P_D_AWIDTH = (C_MC_BURST_LEN == 2)? 6: 5;" "localparam P_D_AWIDTH = (C_MC_BURST_LEN == 2)? 6: 6;"
  } "MIG r_channel"
}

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
# Verify synthesis read every patched MIG file and did not regenerate over them.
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
check_patch_kept [lindex $mig_mc 0]  "fwe_mc_dbg_r"  $vds_list "MIG mc tap"
check_patch_kept [lindex $mig_mem 0] "= dbg_out_mc;" $vds_list "MIG mem_intfc tap"
check_patch_kept [lindex $mig_top 0] "fwe_mig_dbg_r" $vds_list "MIG top tap"
if {$migfix eq "on"} {
  check_patch_kept [lindex $gen 0] "localparam P_DEPTH = 62;" $vds_list "MIG r_channel"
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
