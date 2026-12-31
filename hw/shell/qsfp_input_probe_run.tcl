# SPDX-License-Identifier: GPL-3.0-or-later
# Volatile-JTAG runner for fwe_qsfp_input_probe (ZERO flash writes).
# Verifies target EFUSE_DNA before programming when expected_dna is non-empty.
# Usage:
#   vivado -mode batch -nojournal -nolog -source qsfp_input_probe_run.tcl -tclargs <out_dir> [expected_dna]

set out_dir [file normalize [lindex $argv 0]]
set expected_dna ""
if {[llength $argv] >= 2} {
    set expected_dna [string toupper [string trim [lindex $argv 1]]]
}

set ltx_file [file join $out_dir "qsfp_input_probe.ltx"]
if {![file isfile $ltx_file]} {
    error "Missing LTX file: $ltx_file"
}

open_hw_manager
connect_hw_server -allow_non_jtag
open_hw_target
set dev [lindex [get_hw_devices xcku5p*] 0]
if {$dev eq ""} {
    error "No xcku5p device found on JTAG target"
}
current_hw_device $dev
refresh_hw_device $dev

set actual_dna [string toupper [string trim [get_property REGISTER.EFUSE.FUSE_DNA $dev]]]
puts "TARGET_FUSE_DNA: $actual_dna"
if {$expected_dna ne "" && $actual_dna ne $expected_dna} {
    error "EFUSE_DNA mismatch: expected $expected_dna, got $actual_dna (refusing to program)"
}

foreach variant {nopull pulldown pullup} {
    set bit_file [file join $out_dir "qsfp_input_probe_${variant}.bit"]
    if {![file isfile $bit_file]} {
        error "Missing bitstream: $bit_file"
    }
    puts "=== PROGRAMMING VOLATILE JTAG VARIANT: $variant ==="
    set_property PROGRAM.FILE $bit_file $dev
    set_property PROBES.FILE $ltx_file $dev
    set_property FULL_PROBES.FILE $ltx_file $dev
    program_hw_devices $dev
    refresh_hw_device $dev

    if {$variant eq "nopull"} {
        # Wait >2.2s so two full 1.000000s measurement windows complete cleanly after startup
        after 2300
    } else {
        after 300
    }

    set vios [get_hw_vios -of_objects $dev]
    if {[llength $vios] == 0} {
        error "No hw_vio detected after programming $bit_file"
    }
    refresh_hw_vio $vios
    foreach p [lsort -dictionary [get_hw_probes -of_objects $vios]] {
        catch { set_property INPUT_VALUE_RADIX HEX $p }
        puts "RESULT_${variant}: [get_property NAME $p] = [get_property INPUT_VALUE $p]"
    }
}

close_hw_target
disconnect_hw_server
close_hw_manager
exit
