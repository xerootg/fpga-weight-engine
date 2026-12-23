# SPDX-License-Identifier: GPL-3.0-only
#
# M2 go/no-go in-context build: run the standard shell flow (validate mode: project + BD + MIG
# patches), then add the option C skeleton cells (tail domain + K=64 array skeleton) to the block
# design, and run synthesis and place-and-route. Reports utilization and per-clock timing into
# reports/ so the tail-domain 666.5 MHz closure is measured in context, not OOC.
# Usage: vivado -mode batch -nojournal -source gonogo_build.tcl -tclargs <fpga_sio> <repo> <jobs> validate
set sio  [file normalize [lindex $argv 0]]
set repo [file normalize [lindex $argv 1]]
set jobs [expr {[llength $argv] > 2 ? [lindex $argv 2] : 2}]

source $repo/hw/shell/build_fwe.tcl
if {$mode ne "validate"} { error "gonogo_build.tcl requires build_fwe.tcl to run in validate mode" }

# ---- option C skeleton cells ----
create_bd_cell -type module -reference fwe_tail_skel fwe_tail_0
connect_bd_net [get_bd_pins ddr4_0/c0_ddr4_ui_clk]              [get_bd_pins fwe_tail_0/ui_clk]
connect_bd_net [get_bd_pins rst_ddr4_0_333M/peripheral_aresetn] [get_bd_pins fwe_tail_0/ui_rstn]
create_bd_cell -type module -reference fwe_k64_array fwe_k64_0
connect_bd_net [get_bd_pins fwe_tail_0/tail_clk] [get_bd_pins fwe_k64_0/clk]
connect_bd_net [get_bd_pins fwe_tail_0/tail_rstn] [get_bd_pins fwe_k64_0/rstn]
# Observable sinks so synthesis does not prune the dangling skeletons: both status words reach
# the host through axi_gpio_0's 32-bit input channel (usr_access readback is dropped in this build).
connect_bd_net [get_bd_pins fwe_k64_0/status] [get_bd_pins fwe_tail_0/k64_status]
delete_bd_objs [get_bd_nets -of_objects [get_bd_pins axi_gpio_0/gpio_io_i]]
connect_bd_net [get_bd_pins fwe_tail_0/status] [get_bd_pins axi_gpio_0/gpio_io_i]
validate_bd_design
save_bd_design
puts "BUILDNOTE GONOGO_CELLS_OK"

generate_target all [get_files XCKU5P_SINGLE_QSFP_dma_ddr4.bd]

foreach r {synth_1 impl_1} { catch {set_property AUTO_INCREMENTAL_CHECKPOINT 0 [get_runs $r]} }
launch_runs impl_1 -to_step route_design -jobs $jobs
wait_on_run impl_1
set status [get_property STATUS [get_runs impl_1]]
puts "BUILDNOTE IMPL_STATUS=$status"
if {[get_property PROGRESS [get_runs impl_1]] ne "100%" || ![string match "*route_design Complete*" $status]} {
    puts "BUILDNOTE IMPL_FAIL"
    error "implementation did not complete: $status"
}

open_run impl_1
file mkdir reports
report_utilization    -file reports/utilization.rpt
report_utilization    -hierarchical -file reports/util_hier.rpt
report_timing_summary -file reports/timing_summary.rpt
puts "BUILDNOTE GONOGO_REPORTS_OK"
puts "BUILDNOTE DONE (gonogo)"
