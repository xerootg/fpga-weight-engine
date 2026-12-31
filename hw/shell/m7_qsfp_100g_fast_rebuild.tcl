# SPDX-License-Identifier: GPL-3.0-only
# Fast incremental rebuild of fwe_qsfp_0 + synth_1 + impl_1 inside an existing m7 project
# (reusing all 19 untouched OOC IP .dcp checkpoints: ddr4_0, xdma_0, fwe_0, fwe_uram_0,
#  gtwiz_qsfp28_100g, vio_qsfp_0, axi_smc*, etc. so rebuild completes in ~8 minutes).

set xpr [file normalize [lindex $argv 0]]
open_project $xpr
update_compile_order -fileset sources_1
catch { update_module_reference XCKU5P_SINGLE_QSFP_dma_ddr4_fwe_qsfp_0_0 }

foreach r [get_runs] { catch {set_property AUTO_INCREMENTAL_CHECKPOINT 0 $r} }
foreach r [get_runs -quiet XCKU5P_SINGLE_QSFP_dma_ddr4_fwe_qsfp_0_0_synth_1] {
    reset_run $r
}
reset_run synth_1
reset_run impl_1
set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.IS_ENABLED true [get_runs impl_1]

launch_runs impl_1 -to_step write_bitstream -jobs 2
wait_on_run impl_1
set status [get_property STATUS [get_runs impl_1]]
puts "BUILDNOTE IMPL_STATUS=$status"
if {[get_property PROGRESS [get_runs impl_1]] ne "100%" || ![string match "*write_bitstream Complete*" $status]} {
    puts "BUILDNOTE IMPL_FAIL"
    error "implementation did not complete: $status"
}

open_run impl_1

set pdir [get_property DIRECTORY [current_project]]
set mig_mc  [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/controller/ddr4_v2_2_mc.sv]
set mig_mem [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/ip_top/*_ddr4_0_0_ddr4_mem_intfc.sv]
set mig_top [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/ip_top/*_ddr4_0_0_ddr4.sv]
set gen     [glob -nocomplain $pdir/*.gen/sources_1/bd/*/ip/*_ddr4_0_0/rtl/axi/ddr4_v2_2_axi_r_channel.sv]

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
set lutram_cells [llength [get_cells -hierarchical -filter {REF_NAME == RAM32M16}]]
puts "BUILDNOTE WNS=$wns WHS=$whs URAM_CELLS=$uram_cells RAM32M16_CELLS=$lutram_cells"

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
puts "BUILDNOTE DONE (m7_qsfp_100g fast rebuild)"
