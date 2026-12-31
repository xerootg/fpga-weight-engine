# SPDX-License-Identifier: GPL-3.0-or-later
# Volatile-JTAG runner for 13-pin multiplexed SFF-8636 I2C + GPIO discovery & optical diagnostics.
# ZERO flash writes; verifies target EFUSE_DNA before programming.
# Usage:
#   vivado -mode batch -nojournal -nolog -source qsfp_i2c_probe_run.tcl -tclargs <out_dir> [expected_dna]

set out_dir [file normalize [lindex $argv 0]]
set expected_dna ""
if {[llength $argv] >= 2} {
    set expected_dna [string toupper [string trim [lindex $argv 1]]]
}

set pin_names {A10 A9 E11 F9 G9 H11 H9 J9 J10 J11 C12 H12 J12}
set bit_file [file join $out_dir "qsfp_i2c_probe.bit"]
set ltx_file [file join $out_dir "qsfp_i2c_probe.ltx"]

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

set_property PROGRAM.FILE $bit_file $dev
set_property PROBES.FILE $ltx_file $dev
set_property FULL_PROBES.FILE $ltx_file $dev
program_hw_devices $dev
refresh_hw_device $dev
after 200

set vio [lindex [get_hw_vios -of_objects $dev] 0]
if {$vio eq ""} {
    error "No hw_vio found"
}

foreach p [get_hw_probes -of_objects $vio] {
    set nm [get_property NAME $p]
    puts "FOUND_PROBE: $nm"
    if {[string first "vio_status" $nm] >= 0} {
        set p_status $p; set_property INPUT_VALUE_RADIX HEX $p
    } elseif {[string first "rd_data" $nm] >= 0} {
        set p_rdata $p; set_property INPUT_VALUE_RADIX HEX $p
    } elseif {[string first "hit_slot_q\[0\]" $nm] >= 0} {
        set p_hit0 $p; set_property INPUT_VALUE_RADIX HEX $p
    } elseif {[string first "hit_slot_q\[1\]" $nm] >= 0} {
        set p_hit1 $p; set_property INPUT_VALUE_RADIX HEX $p
    } elseif {[string first "hit_slot_q\[2\]" $nm] >= 0} {
        set p_hit2 $p; set_property INPUT_VALUE_RADIX HEX $p
    } elseif {[string first "hit_slot_q\[3\]" $nm] >= 0} {
        set p_hit3 $p; set_property INPUT_VALUE_RADIX HEX $p
    } elseif {[string first "vio_cmd0" $nm] >= 0} {
        set p_cmd0 $p; set_property OUTPUT_VALUE_RADIX HEX $p
    } elseif {[string first "vio_cmd1" $nm] >= 0} {
        set p_cmd1 $p; set_property OUTPUT_VALUE_RADIX HEX $p
    }
}

refresh_hw_vio $vio
puts "BOOT_HIGHZ_STATUS: 0x[get_property INPUT_VALUE $p_status]"

# 1. Trigger hardware auto-scanner across all 1,872 (MOD_SEL_L, SCL, SDA) combinations
set_property OUTPUT_VALUE 1E000000 $p_cmd0
set_property OUTPUT_VALUE 8001E000 $p_cmd1
commit_hw_vio [list $p_cmd0 $p_cmd1]
after 1200
refresh_hw_vio $vio
set st_hex [get_property INPUT_VALUE $p_status]
scan $st_hex "%x" st_val
set tries 0
while {(($st_val >> 27) & 1) && $tries < 30} {
    after 200
    refresh_hw_vio $vio
    set st_hex [get_property INPUT_VALUE $p_status]
    scan $st_hex "%x" st_val
    incr tries
}
puts "AUTOSCAN_DONE_STATUS: 0x$st_hex (hit_count=[expr {($st_val >> 28) & 0xF}])"

set hit_probes [list $p_hit0 $p_hit1 $p_hit2 $p_hit3]
set hits {}
for {set idx 0} {$idx < 4} {incr idx} {
    set h_hex [get_property INPUT_VALUE [lindex $hit_probes $idx]]
    scan $h_hex "%x" h_val
    puts "HIT_SLOT_${idx}: 0x$h_hex"
    if {($h_val >> 31) & 1} {
        set m_i   [expr {($h_val >> 24) & 0xF}]
        set scl_i [expr {($h_val >> 20) & 0xF}]
        set sda_i [expr {($h_val >> 16) & 0xF}]
        set b0    [expr {($h_val >> 8)  & 0xFF}]
        set b1    [expr {$h_val & 0xFF}]
        set m_nm  [expr {$m_i < 13 ? [lindex $pin_names $m_i] : "NONE(HighZ)"}]
        puts [format "  DECODED_HIT_%d: mod_sel=%s(%d) scl=%s(%d) sda=%s(%d) byte0=0x%02X byte1=0x%02X" \
            $idx $m_nm $m_i [lindex $pin_names $scl_i] $scl_i [lindex $pin_names $sda_i] $sda_i $b0 $b1]
        lappend hits [list $m_i $scl_i $sda_i $b0 $b1]
    }
}

set ::man_toggle 0
set ::scan_bit 1

proc manual_i2c {vio p_cmd0 p_cmd1 p_status p_rdata scl_i sda_i gpio_mask is_write dev_addr reg_addr wr_data bclear} {
    set ::man_toggle [expr {1 - $::man_toggle}]
    set w0 [expr { \
        (($bclear & 1) << 31) | \
        (($sda_i & 0xF) << 25) | \
        (($wr_data & 0xFF) << 17) | \
        (($reg_addr & 0xFF) << 9) | \
        (($dev_addr & 0x7F) << 2) | \
        (($is_write & 1) << 1) | \
        ($::man_toggle & 1) \
    }]
    set w1 [expr { \
        (($::scan_bit & 1) << 31) | \
        (($scl_i & 0xF) << 13) | \
        ($gpio_mask & 0x1FFF) \
    }]
    set_property OUTPUT_VALUE [format "%08X" $w0] $p_cmd0
    set_property OUTPUT_VALUE [format "%08X" $w1] $p_cmd1
    commit_hw_vio [list $p_cmd0 $p_cmd1]
    after 5
    refresh_hw_vio $vio
    scan [get_property INPUT_VALUE $p_status] "%x" st
    set tries 0
    while {(($st >> 23) & 1) && $tries < 20} {
        after 5
        refresh_hw_vio $vio
        scan [get_property INPUT_VALUE $p_status] "%x" st
        incr tries
    }
    set err [expr {($st >> 24) & 0x7}]
    set rd  [get_property INPUT_VALUE $p_rdata]
    return [list $err [format "%08X" $st] $rd]
}

proc set_gpio_only {vio p_cmd0 p_cmd1 p_status scl_i sda_i gpio_mask} {
    set w0 [expr {(($sda_i & 0xF) << 25) | ($::man_toggle & 1)}]
    set w1 [expr {(($::scan_bit & 1) << 31) | (($scl_i & 0xF) << 13) | ($gpio_mask & 0x1FFF)}]
    set_property OUTPUT_VALUE [format "%08X" $w0] $p_cmd0
    set_property OUTPUT_VALUE [format "%08X" $w1] $p_cmd1
    commit_hw_vio [list $p_cmd0 $p_cmd1]
    after 10
    refresh_hw_vio $vio
    return [get_property INPUT_VALUE $p_status]
}

proc dump_256 {tag vio p_cmd0 p_cmd1 p_status p_rdata scl_i sda_i gpio_mask} {
    # Select Upper Page 00h (write 0x00 to byte 0x7F)
    lassign [manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $scl_i $sda_i $gpio_mask 1 0x50 0x7F 0x00 1] err_pg st_pg _
    puts "DUMP_${tag}_PAGE00_SEL: err=$err_pg st=0x$st_pg"
    after 20
    set hex_all ""
    for {set off 0} {$off < 256} {incr off 4} {
        set bc [expr {$off == 0 ? 1 : 0}]
        lassign [manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $scl_i $sda_i $gpio_mask 0 0x50 $off 0x00 $bc] err st rd
        if {$err != 0} {
            puts "DUMP_${tag}_ERR_AT_[format %02X $off]: err=$err st=0x$st"
        }
        set rd_pad [format "%08s" $rd]
        regsub -all { } $rd_pad {0} rd_pad
        append hex_all $rd_pad
    }
    puts "SFF8636_HEX_${tag}: $hex_all"
    refresh_hw_vio $vio
    puts "SFF8636_FINAL_ST_${tag}: 0x[get_property INPUT_VALUE $p_status]"
}

# 2. Inspect every hit to distinguish onboard AT24C04 EEPROM vs SFF-8636 QSFP28
set qsfp_found 0
set q_m 13
set q_scl 0
set q_sda 0

foreach h $hits {
    lassign $h m_i scl_i sda_i b0 b1
    set mask [expr {$m_i < 13 ? (1 << $m_i) : 0}]
    # Test 0x51 (AT24C04 upper page ACKs 0x51; SFF-8636 QSFP28 NACKs 0x51!)
    lassign [manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $scl_i $sda_i $mask 0 0x51 0x00 0x00 1] err51 st51 rd51
    lassign [manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $scl_i $sda_i $mask 0 0x50 128  0x00 1] err128 st128 rd128
    puts [format "CHECK_HIT m=%d scl=%d sda=%d: 0x51_err=%d(rd=0x%s) 0x50@128_err=%d(rd=0x%s)" \
        $m_i $scl_i $sda_i $err51 $rd51 $err128 $rd128]
    scan $rd128 "%x" v128
    set id128 [expr {($v128 >> 24) & 0xFF}]
    if {$b0 == 0x11 || $b0 == 0x0D || $b0 == 0x0C || $id128 == 0x11 || $id128 == 0x0D || ($err51 != 0 && $err128 == 0)} {
        set qsfp_found 1
        set q_m   $m_i
        set q_scl $scl_i
        set q_sda $sda_i
    } else {
        dump_256 "OTHER_BUS_m${m_i}_scl${scl_i}_sda${sda_i}" $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $scl_i $sda_i $mask
    }
}

if {$qsfp_found} {
    set base_mask [expr {$q_m < 13 ? (1 << $q_m) : 0}]
    puts "=== CONFIRMED QSFP28 I2C BUS: MOD_SEL_L=[expr {$q_m < 13 ? [lindex $pin_names $q_m] : {TIED_LOW}}] SCL=[lindex $pin_names $q_scl] SDA=[lindex $pin_names $q_sda] ==="

    # Dump 1: Default LP_MODE = High-Z (1) state BEFORE asserting any control pin other than MOD_SEL_L
    set_gpio_only $vio $p_cmd0 $p_cmd1 $p_status $q_scl $q_sda $base_mask
    after 100
    dump_256 "QSFP_LPMODE_HIGH_DEFAULT" $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $base_mask

    # Pin-by-pin test of remaining EXT_PULL_HIGH pins to identify RESET_L and LP_MODE
    set reset_idx -1
    set lpmode_idx -1
    for {set p 0} {$p < 13} {incr p} {
        if {$p == $q_m || $p == $q_scl || $p == $q_sda} continue
        set test_mask [expr {$base_mask | (1 << $p)}]
        set st_gpio [set_gpio_only $vio $p_cmd0 $p_cmd1 $p_status $q_scl $q_sda $test_mask]
        after 350
        lassign [manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $test_mask 0 0x50 0   0x00 1] e0  s0  r0
        lassign [manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $test_mask 0 0x50 34  0x00 0] e34 s34 r34
        lassign [manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $test_mask 0 0x50 42  0x00 0] e42 s42 r42
        lassign [manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $test_mask 0 0x50 50  0x00 0] e50 s50 r50
        puts [format "PIN_TEST p=%2d (%-3s) low: st=0x%s e0=%d b0..3=0x%s rx12=0x%s tx_bias12=0x%s tx_pwr12=0x%s" \
            $p [lindex $pin_names $p] $st_gpio $e0 $r0 $r34 $r42 $r50]

        if {$e0 != 0} {
            set reset_idx $p
            # Release RESET_L back to High-Z and wait 600 ms for module reboot
            set_gpio_only $vio $p_cmd0 $p_cmd1 $p_status $q_scl $q_sda $base_mask
            after 650
        } else {
            scan $r42 "%x" bias_v
            scan $r50 "%x" txp_v
            if {$bias_v > 0 || $txp_v > 0} {
                set lpmode_idx $p
            }
            set_gpio_only $vio $p_cmd0 $p_cmd1 $p_status $q_scl $q_sda $base_mask
            after 150
        }
    }

    puts "PIN_ID_SUMMARY: reset_idx=$reset_idx lpmode_idx=$lpmode_idx"
    set active_mask $base_mask
    if {$lpmode_idx >= 0} {
        set active_mask [expr {$base_mask | (1 << $lpmode_idx)}]
        puts "ASSERTING HARDWARE LP_MODE=0 ON PIN [lindex $pin_names $lpmode_idx]"
    }
    set_gpio_only $vio $p_cmd0 $p_cmd1 $p_status $q_scl $q_sda $active_mask
    after 650
    dump_256 "QSFP_HW_LPMODE_LOW" $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $active_mask

    # Also test software SFF-8636 Tx1..4 Disable = 0x00 (byte 86) & Power_override=1, Power_set=0 (byte 93 = 0x01)
    manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $active_mask 1 0x50 86 0x00 1
    manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $active_mask 1 0x50 93 0x01 0
    after 650
    dump_256 "QSFP_SW_HIGHPOWER_TXEN" $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $active_mask
}

close_hw_target
disconnect_hw_server
close_hw_manager
exit
