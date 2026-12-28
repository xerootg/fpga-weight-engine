# SPDX-License-Identifier: GPL-3.0-only
#
# M6 P2P UltraRAM-BAR + DDR4 build:
#   - Standard M4 engine shell (`fwe_0` at 333.25 MHz `ui_clk` with `URAM_BYTES = 2097152`, `2 GiB` DDR4-2666
#     at `0x0000_0000..0x7FFF_FFFF` for resident hot experts, `axi_quad_spi_0` at `BAR0 + 0x0000` for QSPI boot
#     flash updates).
#   - Adds `fwe_uram_0` (`fwe_uram_wrap`, 2.00 MiB = 64 x URAM288 true-dual-port SRAM at 333.25 MHz):
#       * Port A (`s_axi_a`): wired directly to XDMA `M_AXI_BYPASS` (`BAR4`, 2 MiB 64-bit prefetchable) via a
#         dedicated 1-to-1 `axi_smc_byp` bridge so NVMe P2P READs (`0000:02:00.0`) and host write-combining MMIO
#         stream directly into UltraRAM with zero DDR4/MIG bus contention and ~20 ns BRESP latency.
#       * Port B (`s_axi_b`): wired to `axi_smc/M01_AXI` at `0x8000_0000..0x801F_FFFF` (reachable by both
#         `fwe_0/m_axi` at 1.000 beat/cycle = 10.66 GB/s and `xdma_0/M_AXI` H2C/C2H).
#
# Usage (from an empty build directory):
#   vivado -mode batch -nojournal -source p2p_uram_bar_build.tcl \
#          -tclargs <fpga_sio> <repo> [jobs] [validate|full]
set sio   [file normalize [lindex $argv 0]]
set repo  [file normalize [lindex $argv 1]]
set jobs  [expr {[llength $argv] > 2 ? [lindex $argv 2] : 1}]
set bmode [expr {[llength $argv] > 3 ? [lindex $argv 3] : "full"}]
if {$bmode ni {validate full}} { error "4th arg must be validate or full (got $bmode)" }

# Run build_fwe.tcl in validate mode first so we can wire BAR4 -> fwe_uram_0 before target generation.
set orig_argv $argv
set argv [list $sio $repo $jobs validate 64 on]
source $repo/hw/shell/build_fwe.tcl
set argv $orig_argv

set_property XPM_LIBRARIES {XPM_CDC XPM_MEMORY XPM_FIFO} [current_project]

# Enable 2.00 MiB UltraRAM window [0x8000_0000, 0x8020_0000) in fwe_0 (`PARAMS2[31:16] = 2048` KiB).
set_property CONFIG.URAM_BYTES 2097152 [get_bd_cells fwe_0]
puts "BUILDNOTE fwe_0 URAM_BYTES=[get_property CONFIG.URAM_BYTES [get_bd_cells fwe_0]]"

# Enable XDMA PCIe-to-DMA Bypass (BAR4, 64-bit prefetchable, 2 MiB -> AXI 0x0 on Port A of fwe_uram_0).
set_property -dict [list \
    CONFIG.axist_bypass_en {true} \
    CONFIG.axi_bypass_64bit_en {true} \
    CONFIG.axi_bypass_prefetchable {true} \
    CONFIG.axist_bypass_scale {Megabytes} \
    CONFIG.axist_bypass_size {2} \
    CONFIG.pciebar2axibar_axist_bypass {0x0000000000000000} \
] [get_bd_cells xdma_0]

# Instantiate dual-port 2.00 MiB UltraRAM slave on the 333.25 MHz MIG ui_clk domain.
create_bd_cell -type module -reference fwe_uram_wrap fwe_uram_0
connect_bd_net [get_bd_pins ddr4_0/c0_ddr4_ui_clk]              [get_bd_pins fwe_uram_0/clk]
connect_bd_net [get_bd_pins rst_ddr4_0_333M/peripheral_aresetn] [get_bd_pins fwe_uram_0/aresetn]

# Dedicated 1-to-1 SmartConnect from xdma_0/M_AXI_BYPASS (250 MHz) -> fwe_uram_0/s_axi_a (333.25 MHz).
create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 axi_smc_byp
set_property -dict [list CONFIG.NUM_SI 1 CONFIG.NUM_MI 1 CONFIG.NUM_CLKS 2] [get_bd_cells axi_smc_byp]
connect_bd_net [get_bd_pins ddr4_0/c0_ddr4_ui_clk] [get_bd_pins axi_smc_byp/aclk]
connect_bd_net [get_bd_pins xdma_0/axi_aclk]       [get_bd_pins axi_smc_byp/aclk1]
connect_bd_net [get_bd_pins axi_smc_rst_and/Res]   [get_bd_pins axi_smc_byp/aresetn]
connect_bd_intf_net [get_bd_intf_pins xdma_0/M_AXI_BYPASS] [get_bd_intf_pins axi_smc_byp/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins axi_smc_byp/M00_AXI] [get_bd_intf_pins fwe_uram_0/s_axi_a]

# Second master port on axi_smc (333.25 MHz single-clock to fwe_0) -> fwe_uram_0/s_axi_b at 0x8000_0000.
set_property CONFIG.NUM_MI 2 [get_bd_cells axi_smc]
connect_bd_intf_net [get_bd_intf_pins axi_smc/M01_AXI] [get_bd_intf_pins fwe_uram_0/s_axi_b]

set uram_seg_a [get_bd_addr_segs -of_objects [get_bd_intf_pins fwe_uram_0/s_axi_a]]
set uram_seg_b [get_bd_addr_segs -of_objects [get_bd_intf_pins fwe_uram_0/s_axi_b]]
puts "BUILDNOTE uram_seg_a=$uram_seg_a uram_seg_b=$uram_seg_b"

assign_bd_address -offset 0x00000000 -range 0x00200000 \
    -target_address_space [get_bd_addr_spaces xdma_0/M_AXI_BYPASS] $uram_seg_a -force
assign_bd_address -offset 0x80000000 -range 0x00200000 \
    -target_address_space [get_bd_addr_spaces fwe_0/m_axi] $uram_seg_b -force
assign_bd_address -offset 0x80000000 -range 0x00200000 \
    -target_address_space [get_bd_addr_spaces xdma_0/M_AXI] $uram_seg_b -force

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
puts "BUILDNOTE URAM_BAR_VALIDATE_OK"

# Regenerate BD output products and ensure exact-match MIG patches remain intact.
config_ip_cache -disable_cache
generate_target all [get_files XCKU5P_SINGLE_QSFP_dma_ddr4.bd]

set pdir [get_property DIRECTORY [current_project]]
set mig_mc  [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/controller/ddr4_v2_2_mc.sv]
set mig_mem [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/ip_top/*_ddr4_0_0_ddr4_mem_intfc.sv]
set mig_top [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/ip_top/*_ddr4_0_0_ddr4.sv]
set gen     [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/axi/ddr4_v2_2_axi_r_channel.sv]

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
    puts "BUILDNOTE DONE (p2p_uram_bar validate only)"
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
check_patch_kept [lindex $mig_mc 0]  "fwe_mc_dbg_r"            $vds_list "MIG mc tap"
check_patch_kept [lindex $mig_mem 0] "= dbg_out_mc;"           $vds_list "MIG mem_intfc tap"
check_patch_kept [lindex $mig_top 0] "fwe_mig_dbg_r"           $vds_list "MIG top tap"
check_patch_kept [lindex $gen 0]     "localparam P_DEPTH = 62;" $vds_list "MIG r_channel"

file mkdir reports
report_timing_summary -file reports/timing_summary.rpt
report_utilization -file reports/utilization.rpt
report_utilization -hierarchical -file reports/util_hier.rpt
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
} else {
    foreach b $bits {
        file copy -force $b reports/p2p_uram_bar.bit
        puts "BUILDNOTE BIT $b"
    }
    puts "BUILDNOTE TIMING_OK"
}
puts "BUILDNOTE DONE (p2p_uram_bar)"
