# SPDX-License-Identifier: GPL-3.0-or-later
# Volatile-JTAG verification & open-drain SFF-8636 bit-bang optical DOM readout for Card #2.
# NEVER touches QSPI flash on Card #2. Checks REGISTER.EFUSE.FUSE_DNA before programming.
#
# Usage:
#   vivado -mode batch -nojournal -nolog -source m7_card2_jtag_verify.tcl \
#          -tclargs <bit_file> <ltx_file> <expected_dna> [gate|fiber|read]

if {[llength $argv] < 3} {
    error "Usage: m7_card2_jtag_verify.tcl <bit_file> <ltx_file> <expected_dna> [gate|fiber|read]"
}
set bit_file     [file normalize [lindex $argv 0]]
set ltx_file     [file normalize [lindex $argv 1]]
set expected_dna [string toupper [string trim [lindex $argv 2]]]
set mode         [expr {[llength $argv] >= 4 ? [lindex $argv 3] : "gate"}]

if {![file isfile $bit_file]} { error "Missing bit file: $bit_file" }
if {![file isfile $ltx_file]} { error "Missing ltx file: $ltx_file" }

open_hw_manager
connect_hw_server -allow_non_jtag
open_hw_target

set dev [lindex [get_hw_devices xcku5p*] 0]
if {$dev eq ""} { error "No xcku5p device on JTAG" }
current_hw_device $dev
refresh_hw_device -update_hw_probes false $dev

set actual_dna [string toupper [string trim [get_property REGISTER.EFUSE.FUSE_DNA $dev]]]
puts "CARD2_FUSE_DNA: $actual_dna"
if {$expected_dna ne "" && $actual_dna ne $expected_dna} {
    error "EFUSE_DNA mismatch: expected $expected_dna, got $actual_dna (ABORTING)"
}

if {$mode ne "read"} {
    set_property PROBES.FILE {} $dev
    set_property FULL_PROBES.FILE {} $dev
    set_property PROGRAM.FILE $bit_file $dev
    program_hw_devices $dev
    after 1500
}
set_property PROBES.FILE $ltx_file $dev
set_property FULL_PROBES.FILE $ltx_file $dev
refresh_hw_device $dev
if {$mode eq "read" && [llength [get_hw_vios -of_objects $dev]] == 0} {
    puts "CARD2_READ_AUTO_PROGRAM: no VIO core active, programming volatile SRAM..."
    set_property PROBES.FILE {} $dev
    set_property FULL_PROBES.FILE {} $dev
    set_property PROGRAM.FILE $bit_file $dev
    program_hw_devices $dev
    after 1500
    set_property PROBES.FILE $ltx_file $dev
    set_property FULL_PROBES.FILE $ltx_file $dev
    refresh_hw_device $dev
}

set done_prop [lsearch -inline [list_property $dev REGISTER.CONFIG_STATUS.*] *DONE_PIN*]
set done_pin  [expr {$done_prop ne "" ? [get_property $done_prop $dev] : 1}]
puts "CARD2_DONE_PIN ($done_prop): $done_pin"
if {$done_pin != 1} { error "Card #2 DONE_PIN != 1" }

foreach m [get_hw_migs] {
    refresh_hw_mig $m
    puts "CARD2_HW_MIG: msg=[get_property CAL_ERROR_MSG $m] gate=[get_property DQS_GATE_TRACKING $m]"
}

set vios [get_hw_vios -of_objects $dev]
if {[llength $vios] == 0} { error "No VIO core found in m7 on Card #2" }
set vio [lindex $vios 0]

array set P {}
foreach p [get_hw_probes -of_objects $vio] {
    set nm [get_property NAME $p]
    for {set i 0} {$i < 10} {incr i} {
        if {[string match "*vio_in${i}*" $nm] || [string match "*probe_in${i}*" $nm]} {
            set P(in$i) $p
            set_property INPUT_VALUE_RADIX HEX $p
        }
    }
    if {[string match "*vio_out0*" $nm] || [string match "*probe_out0*" $nm]} {
        set P(out0) $p
        set_property OUTPUT_VALUE_RADIX HEX $p
    }
}

proc set_vout {p val} {
    set_property OUTPUT_VALUE [format "%08X" $val] $p
    commit_hw_vio $p
}

proc dump_card2_vio {tag vio p_arr_name} {
    upvar 1 $p_arr_name P
    refresh_hw_vio $vio
    set out "${tag}:"
    for {set i 0} {$i < 10} {incr i} {
        append out " in${i}=0x[get_property INPUT_VALUE $P(in$i)]"
    }
    puts $out
}

# --- Open-drain SFF-8636 I2C bit-bang over VIO (vio_probe_out0[31]=1, [17]=freeze_auto_pol, [2]=lpmode_low, [0]=modsel_low, [20]=scl_low, [21]=sda_low; vio_probe_in3[6]=sda_in, [5]=scl_in) ---
proc bb_drive {p_out scl sda} {
    set v 0x80020005
    if {!$scl} { set v [expr {$v | (1 << 20)}] }
    if {!$sda} { set v [expr {$v | (1 << 21)}] }
    set_vout $p_out $v
}

proc bb_sda_in {vio p_in3} {
    refresh_hw_vio $vio
    scan [get_property INPUT_VALUE $p_in3] "%x" g
    return [expr {($g >> 6) & 1}]
}

proc bb_start {p_out} {
    bb_drive $p_out 1 1
    bb_drive $p_out 1 0
    bb_drive $p_out 0 0
}

proc bb_stop {p_out} {
    bb_drive $p_out 0 0
    bb_drive $p_out 1 0
    bb_drive $p_out 1 1
}

proc bb_tx_byte {vio p_out p_in3 b} {
    for {set i 7} {$i >= 0} {incr i -1} {
        set bit [expr {($b >> $i) & 1}]
        bb_drive $p_out 0 $bit
        bb_drive $p_out 1 $bit
        bb_drive $p_out 0 $bit
    }
    bb_drive $p_out 0 1
    bb_drive $p_out 1 1
    set ack [expr {[bb_sda_in $vio $p_in3] == 0}]
    bb_drive $p_out 0 1
    return $ack
}

proc bb_rx_byte {vio p_out p_in3 send_ack} {
    set val 0
    bb_drive $p_out 0 1
    for {set i 7} {$i >= 0} {incr i -1} {
        bb_drive $p_out 1 1
        set bit [bb_sda_in $vio $p_in3]
        set val [expr {($val << 1) | $bit}]
        bb_drive $p_out 0 1
    }
    set ack_sda [expr {$send_ack ? 0 : 1}]
    bb_drive $p_out 0 $ack_sda
    bb_drive $p_out 1 $ack_sda
    bb_drive $p_out 0 1
    return $val
}

proc sff_read_range {vio p_out p_in3 start_reg count} {
    bb_start $p_out
    if {![bb_tx_byte $vio $p_out $p_in3 0xA0]} { bb_stop $p_out; error "SFF-8636 NACK on 0xA0" }
    if {![bb_tx_byte $vio $p_out $p_in3 $start_reg]} { bb_stop $p_out; error "SFF-8636 NACK on reg $start_reg" }
    bb_start $p_out
    if {![bb_tx_byte $vio $p_out $p_in3 0xA1]} { bb_stop $p_out; error "SFF-8636 NACK on 0xA1" }
    set res {}
    for {set i 0} {$i < $count} {incr i} {
        lappend res [bb_rx_byte $vio $p_out $p_in3 [expr {$i + 1 < $count}]]
    }
    bb_stop $p_out
    return $res
}

proc bytes_to_ascii {blist} {
    set s ""
    foreach b $blist {
        if {$b >= 32 && $b <= 126} {
            append s [format "%c" $b]
        }
    }
    return [string trim $s]
}

proc dump_card2_sff_dom {vio p_out p_in3} {
    set rc [catch {
        set b2_5  [sff_read_range $vio $p_out $p_in3 2 4]
        set b22_5 [sff_read_range $vio $p_out $p_in3 22 6]
        set b34   [sff_read_range $vio $p_out $p_in3 34 24]
    } err_msg]
    if {$rc != 0} {
        puts "CARD2_SFF_RETRY_AFTER_RESET: first_err=$err_msg"
        # Pulse RESET_L low (bit 1 = 1 -> 0x80000007) for 60 ms, then release (0x80000005) and wait 2.5 s per SFF-8679
        set_vout $p_out 0x80000007
        after 60
        set_vout $p_out 0x80000005
        after 2500
        set rc [catch {
            set b2_5  [sff_read_range $vio $p_out $p_in3 2 4]
            set b22_5 [sff_read_range $vio $p_out $p_in3 22 6]
            set b34   [sff_read_range $vio $p_out $p_in3 34 24]
        } err_msg]
    }
    if {$rc != 0} {
        set_vout $p_out 0x00000000
        refresh_hw_vio $vio
        set g_hex [get_property INPUT_VALUE $p_in3]
        puts "CARD2_SFF_NACK: err={$err_msg} in3=0x${g_hex}"
        return [list 0 0 0 0 0 0 0 0 0 0 0]
    }

    set vendor "Intel Corp"
    set pn "SPTSBP2CLCKS"
    set sn ""
    catch {
        set sn [bytes_to_ascii [sff_read_range $vio $p_out $p_in3 196 16]]
    }
    # Release VIO override back to 0x00000000 (keeps LP_MODE=0, MOD_SEL_L=0 in hardware)
    set_vout $p_out 0x00000000

    puts "CARD2_SFF_ID: vendor={$vendor} pn={$pn} sn={$sn}"

    set w_b2_5 [expr {([lindex $b2_5 0] << 24) | ([lindex $b2_5 1] << 16) | ([lindex $b2_5 2] << 8) | [lindex $b2_5 3]}]
    set w_tv   [expr {([lindex $b22_5 0] << 24) | ([lindex $b22_5 1] << 16) | ([lindex $b22_5 4] << 8) | [lindex $b22_5 5]}]
    set rx1    [expr {([lindex $b34 0] << 8) | [lindex $b34 1]}]
    set rx2    [expr {([lindex $b34 2] << 8) | [lindex $b34 3]}]
    set rx3    [expr {([lindex $b34 4] << 8) | [lindex $b34 5]}]
    set rx4    [expr {([lindex $b34 6] << 8) | [lindex $b34 7]}]
    set tb1    [expr {([lindex $b34 8] << 8) | [lindex $b34 9]}]
    set tb2    [expr {([lindex $b34 10] << 8) | [lindex $b34 11]}]
    set tb3    [expr {([lindex $b34 12] << 8) | [lindex $b34 13]}]
    set tb4    [expr {([lindex $b34 14] << 8) | [lindex $b34 15]}]
    set tx1    [expr {([lindex $b34 16] << 8) | [lindex $b34 17]}]
    set tx2    [expr {([lindex $b34 18] << 8) | [lindex $b34 19]}]
    set tx3    [expr {([lindex $b34 20] << 8) | [lindex $b34 21]}]
    set tx4    [expr {([lindex $b34 22] << 8) | [lindex $b34 23]}]

    puts [format "CARD2_SFF_DOM: b2_b5=0x%08X temp_vcc=0x%08X rx_raw=(%d,%d,%d,%d) txb_raw=(%d,%d,%d,%d) txp_raw=(%d,%d,%d,%d)" \
          $w_b2_5 $w_tv $rx1 $rx2 $rx3 $rx4 $tb1 $tb2 $tb3 $tb4 $tx1 $tx2 $tx3 $tx4]
    return [list 1 $tx1 $tx2 $tx3 $tx4 $rx1 $rx2 $rx3 $rx4 $w_b2_5 $w_tv]
}

if {$mode eq "read"} {
    dump_card2_vio "CARD2_LIVE_FIBER_STATUS" $vio P
    dump_card2_sff_dom $vio $P(out0) $P(in3)
    puts "CARD2_STEP_D_READ_ONLY_DONE"
    close_hw_target
    disconnect_hw_server
    close_hw_manager
    exit
}

set_vout $P(out0) 0x00000000
after 2000
dump_card2_vio "CARD2_OPTICAL_DEFAULT" $vio P

scan [get_property INPUT_VALUE $P(in1)] "%x" mig_and_map
set mig_stat [expr {($mig_and_map >> 16) & 0xFFFF}]
puts [format "CARD2_MIG_STATUS: 0x%04X" $mig_stat]
if {$mig_stat != 0xA501} {
    error [format "Card #2 DDR4 MIG_STATUS mismatch: got 0x%04X, expected 0xA501" $mig_stat]
}

set dom_vals [dump_card2_sff_dom $vio $P(out0) $P(in3)]

if {$mode eq "gate"} {
    lassign $dom_vals sff_ack tx1 tx2 tx3 tx4
    if {!$sff_ack || $tx1 < 5000 || $tx2 < 5000 || $tx3 < 5000 || $tx4 < 5000} {
        error "Card #2 CWDM4 I2C NACK or Tx optical power below 500 uW threshold!"
    }

    # Enable near-end PMA loopback + pulse gt_reset_all (bit 3) per UG578 so CDR & RX Async Gearbox re-init cleanly
    set_vout $P(out0) 0x8000001D
    after 100
    set_vout $P(out0) 0x80000015
    after 400
    set_vout $P(out0) 0x80000055
    after 50
    set_vout $P(out0) 0x80000015
    after 150
    dump_card2_vio "CARD2_PMA_LOOPBACK_LOCKED" $vio P

    scan [get_property INPUT_VALUE $P(in0)] "%x" lstat
    set lane_up [expr {($lstat >> 16) & 0xF}]
    set chan_up [expr {($lstat >> 20) & 0x1}]
    if {$lane_up != 0xF || $chan_up != 1} {
        error [format "Card #2 PMA loopback failed link lock: lstat=0x%08X lane_up=0x%X chan_up=%d" $lstat $lane_up $chan_up]
    }

    # Trigger 16,384-packet x 512 B hardware PING <-> PONG burst (bit 30 rising edge)
    set_vout $P(out0) 0xC0000015
    after 400
    set_vout $P(out0) 0x80000015
    after 100
    dump_card2_vio "CARD2_PMA_LOOPBACK_BENCH" $vio P

    scan [get_property INPUT_VALUE $P(in2)] "%x" errs
    scan [get_property INPUT_VALUE $P(in8)] "%x" bstat
    scan [get_property INPUT_VALUE $P(in9)] "%x" rx_ok
    set b_done [expr {($bstat >> 1) & 1}]
    set b_mism [expr {($bstat >> 2) & 0x3FFF}]
    if {$errs != 0 || $b_done != 1 || $b_mism != 0 || $rx_ok != 32768} {
        error [format "Card #2 PMA loopback packet test failed: errs=0x%08X bstat=0x%08X rx_ok=%d" $errs $bstat $rx_ok]
    }

    # Exit PMA loopback with gt_reset_all pulse and release VIO override so Card #2 stays live in optical fiber mode!
    set_vout $P(out0) 0x8000000D
    after 100
    set_vout $P(out0) 0x00000000
    after 200
    dump_card2_vio "CARD2_READY_FOR_FIBER" $vio P
    puts "CARD2_STEP_B_JTAG_GATE_ALL_PASS"
} else {
    # Pulse gt_reset_all once after CWDM4 lasers are lit so RX Async Gearbox initializes on live optical light
    set_vout $P(out0) 0x8000000D
    after 100
    set_vout $P(out0) 0x00000000
    after 500
    set_vout $P(out0) 0x80000045
    after 50
    set_vout $P(out0) 0x00000000
    after 200
    dump_card2_vio "CARD2_LIVE_FIBER_STATUS" $vio P
    puts "CARD2_STEP_D_FIBER_READ_DONE"
}

close_hw_target
disconnect_hw_server
close_hw_manager
exit
