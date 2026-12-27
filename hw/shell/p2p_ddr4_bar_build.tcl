# SPDX-License-Identifier: GPL-3.0-only
#
# M5 P2P DDR4-BAR build: standard M4 shell (validate mode, DDR4-2666 + MIG fixes) with the
# XDMA PCIe-to-DMA Bypass Master (M_AXI_BYPASS, 256-bit AXI4-MM, BAR4 64-bit prefetchable,
# 256 MiB) wired directly into axi_smc (S02_AXI) -> ddr4_0 at AXI offset 0x0000_0000.
#
# This exposes the lower 256 MiB of card DDR4 as a direct PCIe peer-write target (BAR4) so an
# NVMe drive on CPU PEG60 (00:06.0) can DMA-write READ payloads straight into FPGA DDR4 over
# PEG60 -> PEG10 P2P without CPU copies, while keeping normal XDMA H2C/C2H (BAR2) and FWE1
# engine CSRs (BAR0) intact for verification and relay A/B comparison.
#
# Usage (from an empty build directory):
#   vivado -mode batch -nojournal -source p2p_ddr4_bar_build.tcl \
#          -tclargs <fpga_sio> <repo> [jobs] [validate|full]
set sio  [file normalize [lindex $argv 0]]
set repo [file normalize [lindex $argv 1]]
set jobs [expr {[llength $argv] > 2 ? [lindex $argv 2] : 1}]
set bmode [expr {[llength $argv] > 3 ? [lindex $argv 3] : "full"}]
if {$bmode ni {validate full}} { error "4th arg must be validate or full (got $bmode)" }

# Force build_fwe.tcl into validate mode so we can add M_AXI_BYPASS before generating targets.
set orig_argv $argv
set argv [list $sio $repo $jobs validate 64 on]
source $repo/hw/shell/build_fwe.tcl
set argv $orig_argv

# ---- Enable XDMA PCIe-to-DMA Bypass (BAR4, 64-bit prefetchable, 256 MiB -> AXI 0x0) ----
set_property -dict [list \
    CONFIG.axist_bypass_en {true} \
    CONFIG.axi_bypass_64bit_en {true} \
    CONFIG.axi_bypass_prefetchable {true} \
    CONFIG.axist_bypass_scale {Megabytes} \
    CONFIG.axist_bypass_size {256} \
    CONFIG.pciebar2axibar_axist_bypass {0x0000000000000000} \
] [get_bd_cells xdma_0]

# Add S02_AXI on axi_smc (clocked by xdma_0/axi_aclk = aclk1, same 250 MHz domain as S00_AXI).
set_property CONFIG.NUM_SI 3 [get_bd_cells axi_smc]
connect_bd_intf_net [get_bd_intf_pins xdma_0/M_AXI_BYPASS] [get_bd_intf_pins axi_smc/S02_AXI]

# Map the 256 MiB BAR4 window to DDR4 base 0x0000_0000.
assign_bd_address -offset 0x00000000 -range 0x10000000 \
    -target_address_space [get_bd_addr_spaces xdma_0/M_AXI_BYPASS] \
    [get_bd_addr_segs ddr4_0/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK] -force

validate_bd_design
save_bd_design

foreach sp [list [get_bd_addr_spaces xdma_0/M_AXI_LITE] \
                 [get_bd_addr_spaces xdma_0/M_AXI] \
                 [get_bd_addr_spaces xdma_0/M_AXI_BYPASS] \
                 [get_bd_addr_spaces fwe_0/m_axi]] {
    foreach s [get_bd_addr_segs -of_objects $sp] {
        puts "BUILDNOTE MAP $sp [get_property OFFSET $s] [get_property RANGE $s] $s"
    }
}
foreach p {DATA_WIDTH NUM_READ_OUTSTANDING NUM_WRITE_OUTSTANDING MAX_BURST_LENGTH FREQ_HZ} {
    puts "BUILDNOTE M_AXI_BYPASS $p=[get_property CONFIG.$p [get_bd_intf_pins xdma_0/M_AXI_BYPASS]]"
}
puts "BUILDNOTE DDR4_BAR_VALIDATE_OK"

# Regenerate BD output products and re-apply MIG patches cleanly after BD modification.
config_ip_cache -disable_cache
generate_target all [get_files XCKU5P_SINGLE_QSFP_dma_ddr4.bd]

set pdir [get_property DIRECTORY [current_project]]
set mig_mc   [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/controller/ddr4_v2_2_mc.sv]
set mig_mem  [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/ip_top/*_ddr4_0_0_ddr4_mem_intfc.sv]
set mig_top  [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/ip_top/*_ddr4_0_0_ddr4.sv]
set gen      [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/axi/ddr4_v2_2_axi_r_channel.sv]

proc ensure_patched {path needle edits label} {
    set f [open $path r]; set txt [read $f]; close $f
    if {[string first $needle $txt] >= 0} {
        puts "BUILDNOTE $label already present: $path"
        return
    }
    patch_exact $path $edits $label
}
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

if {$bmode eq "validate"} {
    puts "BUILDNOTE DONE (p2p_ddr4_bar validate only)"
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
file mkdir reports
report_timing_summary -file reports/timing_summary.rpt
report_utilization -file reports/utilization.rpt
report_utilization -hierarchical -file reports/util_hier.rpt
set wns [get_property SLACK [get_timing_paths -delay_type max]]
set whs [get_property SLACK [get_timing_paths -delay_type min]]
puts "BUILDNOTE WNS=$wns WHS=$whs"
set impl_dir [get_property DIRECTORY [get_runs impl_1]]
set bits [glob -nocomplain $impl_dir/*.bit]
if {$wns eq "" || $whs eq "" || $wns < 0 || $whs < 0} {
    foreach b $bits {
        file rename -force $b $b.timing_fail
        puts "BUILDNOTE QUARANTINED $b.timing_fail"
    }
    puts "BUILDNOTE TIMING_FAIL"
    error "timing not met (WNS=$wns WHS=$whs)"
} else {
    foreach b $bits {
        file copy -force $b reports/p2p_ddr4_bar.bit
        puts "BUILDNOTE BIT $b"
    }
    puts "BUILDNOTE TIMING_OK"
}
puts "BUILDNOTE DONE (p2p_ddr4_bar)"
