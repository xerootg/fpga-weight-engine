# SPDX-License-Identifier: GPL-3.0-or-later
# Volatile-JTAG runner for 100G Quad 227 (4x25.78125G) + CMACE4_X0Y0 + PRBS-31 + SFF-8636 on Card #2.
# ZERO flash writes; checks EFUSE_DNA before programming.

set out_dir [file normalize [lindex $argv 0]]
set expected_dna ""
if {[llength $argv] >= 2} {
    set expected_dna [string toupper [string trim [lindex $argv 1]]]
}

set bit_file [file join $out_dir "qsfp_cmac_probe.bit"]
set ltx_file [file join $out_dir "qsfp_cmac_probe.ltx"]

open_hw_manager
connect_hw_server -allow_non_jtag
open_hw_target
set dev [lindex [get_hw_devices xcku5p*] 0]
current_hw_device $dev
refresh_hw_device $dev

set actual_dna [string toupper [string trim [get_property REGISTER.EFUSE.FUSE_DNA $dev]]]
puts "TARGET_FUSE_DNA: $actual_dna"
if {$expected_dna ne "" && $actual_dna ne $expected_dna} {
    error "EFUSE_DNA mismatch: expected $expected_dna, got $actual_dna"
}

set_property PROGRAM.FILE $bit_file $dev
set_property PROBES.FILE $ltx_file $dev
set_property FULL_PROBES.FILE $ltx_file $dev
program_hw_devices $dev
refresh_hw_device $dev

set vio [lindex [get_hw_vios -of_objects $dev] 0]
foreach p [get_hw_probes -of_objects $vio] {
    set nm [get_property NAME $p]
    if {[string first "vio_stat0" $nm] >= 0} { set p_stat0 $p; set_property INPUT_VALUE_RADIX HEX $p }
    if {[string first "tx_hz"     $nm] >= 0} { set p_txhz  $p; set_property INPUT_VALUE_RADIX HEX $p }
    if {[string first "rx_hz"     $nm] >= 0} { set p_rxhz  $p; set_property INPUT_VALUE_RADIX HEX $p }
    if {[string first "err_sync"  $nm] >= 0} { set p_err   $p; set_property INPUT_VALUE_RADIX HEX $p }
    if {[string first "wcnt_sync" $nm] >= 0} { set p_wcnt  $p; set_property INPUT_VALUE_RADIX HEX $p }
    if {[string first "vio_ctrl"  $nm] >= 0} { set p_ctrl  $p; set_property OUTPUT_VALUE_RADIX HEX $p }
}

proc set_ctrl {p_ctrl val} {
    set_property OUTPUT_VALUE [format "%08X" $val] $p_ctrl
    commit_hw_vio $p_ctrl
}

# 1. Optical Fiber PRBS-31 Mode (0x0805: PRBS-31=1, LP_MODE=0, MOD_SEL_L=0): wait 1.5s for QPLL0 + CWDM4 laser & TX CDR lock!
set_ctrl $p_ctrl 0x00000805
after 1500
refresh_hw_vio $vio
scan [get_property INPUT_VALUE $p_txhz] "%x" txhz_dec
scan [get_property INPUT_VALUE $p_rxhz] "%x" rxhz_dec
puts "OPTICAL_PRBS31_STATUS: stat0=0x[get_property INPUT_VALUE $p_stat0] txusrclk2_hz=$txhz_dec ([format %.6f [expr {$txhz_dec / 1e6}]] MHz) rxusrclk2_hz=$rxhz_dec"

# 2. Read SFF-8636 I2C while Quad 227 transmits live 4 x 25.78125 Gbps PRBS-31 into Intel SPTSBP2CLCKS!
set BIT_BASE 0x0805
set BIT_SCL  0x0008
set BIT_SDA  0x0010

proc rd_sda {vio p_stat0} {
    refresh_hw_vio $vio
    scan [get_property INPUT_VALUE $p_stat0] "%x" st
    return [expr {($st >> 6) & 1}]
}
proc bb_start {p_ctrl base scl sda} {
    set_ctrl $p_ctrl $base
    set_ctrl $p_ctrl [expr {$base | $sda}]
    set_ctrl $p_ctrl [expr {$base | $sda | $scl}]
}
proc bb_stop {p_ctrl base scl sda} {
    set_ctrl $p_ctrl [expr {$base | $sda | $scl}]
    set_ctrl $p_ctrl [expr {$base | $sda}]
    set_ctrl $p_ctrl $base
}
proc bb_tx {vio p_ctrl p_stat0 base scl sda val} {
    for {set b 7} {$b >= 0} {incr b -1} {
        set bit [expr {($val >> $b) & 1}]
        set m [expr {$base | $scl | ($bit ? 0 : $sda)}]
        set_ctrl $p_ctrl $m
        set_ctrl $p_ctrl [expr {$base | ($bit ? 0 : $sda)}]
        set_ctrl $p_ctrl $m
    }
    set_ctrl $p_ctrl [expr {$base | $scl}]
    set_ctrl $p_ctrl $base
    set ack [expr {[rd_sda $vio $p_stat0] == 0}]
    set_ctrl $p_ctrl [expr {$base | $scl}]
    return $ack
}
proc bb_rx {vio p_ctrl p_stat0 base scl sda send_ack} {
    set val 0
    for {set b 7} {$b >= 0} {incr b -1} {
        set_ctrl $p_ctrl [expr {$base | $scl}]
        set_ctrl $p_ctrl $base
        set val [expr {($val << 1) | [rd_sda $vio $p_stat0]}]
        set_ctrl $p_ctrl [expr {$base | $scl}]
    }
    set am [expr {$send_ack ? $sda : 0}]
    set_ctrl $p_ctrl [expr {$base | $scl | $am}]
    set_ctrl $p_ctrl [expr {$base | $am}]
    set_ctrl $p_ctrl [expr {$base | $scl | $am}]
    return $val
}
proc bb_read {vio p_ctrl p_stat0 base scl sda off cnt} {
    bb_start $p_ctrl $base $scl $sda
    set a1 [bb_tx $vio $p_ctrl $p_stat0 $base $scl $sda 0xA0]
    set a2 [bb_tx $vio $p_ctrl $p_stat0 $base $scl $sda $off]
    bb_start $p_ctrl $base $scl $sda
    set a3 [bb_tx $vio $p_ctrl $p_stat0 $base $scl $sda 0xA1]
    set out ""
    for {set i 0} {$i < $cnt} {incr i} {
        append out [format "%02X" [bb_rx $vio $p_ctrl $p_stat0 $base $scl $sda [expr {$i < ($cnt - 1)}]]]
    }
    bb_stop $p_ctrl $base $scl $sda
    return "$a1/$a2/$a3 $out"
}

# Read twice (first read clears startup latched LOS/LOL!)
puts "SFF_LIVE_GTY_LATCHED_B2_5: [bb_read $vio $p_ctrl $p_stat0 $BIT_BASE $BIT_SCL $BIT_SDA 2 4]"
after 150
puts "SFF_LIVE_GTY_CURRENT_B2_5: [bb_read $vio $p_ctrl $p_stat0 $BIT_BASE $BIT_SCL $BIT_SDA 2 4]"
puts "SFF_LIVE_GTY_TEMP_VCC_22_27: [bb_read $vio $p_ctrl $p_stat0 $BIT_BASE $BIT_SCL $BIT_SDA 22 6]"
puts "SFF_LIVE_GTY_DOM_34_57: [bb_read $vio $p_ctrl $p_stat0 $BIT_BASE $BIT_SCL $BIT_SDA 34 24]"

# 3. Near-End PMA Loopback PRBS-31 BER test at 4 x 25.78125 Gbps = 103.125 Gbps (1.0s = >103 Gigabit tested!)
set_ctrl $p_ctrl 0x00000B05 ;# PRBS31 + Loopback + GT reset
after 50
set_ctrl $p_ctrl 0x00000E05 ;# Release GT reset, assert PRBS error counter reset
after 100
set_ctrl $p_ctrl 0x00000A05 ;# Release PRBS counter reset, accumulate over 1.00 s (>1.03e11 bits!)
after 1000
refresh_hw_vio $vio
puts "PMA_LOOPBACK_PRBS31_103G: stat0=0x[get_property INPUT_VALUE $p_stat0] prbs_err=0x[get_property INPUT_VALUE $p_err] rx_words=0x[get_property INPUT_VALUE $p_wcnt]"

# 4. Near-End PMA Loopback CMACE4 100G RS-FEC test (vio_ctrl[11]=0 -> CMACE4 SERDES stream!)
set_ctrl $p_ctrl 0x00000305 ;# CMACE4 stream + Loopback + GT reset
after 50
set_ctrl $p_ctrl 0x00000205 ;# Release GT reset
after 400
refresh_hw_vio $vio
puts "PMA_LOOPBACK_CMACE4_RSFEC: stat0=0x[get_property INPUT_VALUE $p_stat0]"

# 5. Leave Card #2 cleanly in Normal Optical Fiber Mode (LP_MODE=1 low-power idle = 0x00000801 so lasers rest cool when done)
set_ctrl $p_ctrl 0x00000801
after 100

close_hw_target
disconnect_hw_server
close_hw_manager
exit
