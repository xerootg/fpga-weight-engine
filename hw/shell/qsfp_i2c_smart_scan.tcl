# SPDX-License-Identifier: GPL-3.0-or-later
# Smart open-drain characterization + genuine I2C 0x50 discovery (filters stuck/slow pins via 0x7C NACK check).

set out_dir [file normalize [lindex $argv 0]]
set ltx_file [file join $out_dir "qsfp_i2c_probe.ltx"]
set pin_names {A10 A9 E11 F9 G9 H11 H9 J9 J10 J11 C12 H12 J12}

open_hw_manager
connect_hw_server -allow_non_jtag
open_hw_target
set dev [lindex [get_hw_devices xcku5p*] 0]
current_hw_device $dev
set_property PROBES.FILE $ltx_file $dev
set_property FULL_PROBES.FILE $ltx_file $dev
refresh_hw_device $dev

set actual_dna [string toupper [string trim [get_property REGISTER.EFUSE.FUSE_DNA $dev]]]
puts "TARGET_FUSE_DNA: $actual_dna"
if {$actual_dna ne "40020000016AD0C14D914105"} {
    error "EFUSE_DNA mismatch: $actual_dna"
}

set vio [lindex [get_hw_vios -of_objects $dev] 0]
foreach p [get_hw_probes -of_objects $vio] {
    set nm [get_property NAME $p]
    if {[string first "vio_status" $nm] >= 0} {
        set p_status $p; set_property INPUT_VALUE_RADIX HEX $p
    } elseif {[string first "rd_data" $nm] >= 0} {
        set p_rdata $p; set_property INPUT_VALUE_RADIX HEX $p
    } elseif {[string first "vio_cmd0" $nm] >= 0} {
        set p_cmd0 $p; set_property OUTPUT_VALUE_RADIX HEX $p
    } elseif {[string first "vio_cmd1" $nm] >= 0} {
        set p_cmd1 $p; set_property OUTPUT_VALUE_RADIX HEX $p
    }
}

refresh_hw_vio $vio
scan [get_property OUTPUT_VALUE $p_cmd0] "%x" cur_cmd0
scan [get_property OUTPUT_VALUE $p_cmd1] "%x" cur_cmd1
set ::man_toggle [expr {$cur_cmd0 & 1}]
set ::scan_bit   [expr {($cur_cmd1 >> 31) & 1}]

proc set_gpio {vio p_cmd0 p_cmd1 p_status scl_i sda_i gpio_mask} {
    set w0 [expr {(($sda_i & 0xF) << 25) | ($::man_toggle & 1)}]
    set w1 [expr {(($::scan_bit & 1) << 31) | (($scl_i & 0xF) << 13) | ($gpio_mask & 0x1FFF)}]
    set_property OUTPUT_VALUE [format "%08X" $w0] $p_cmd0
    set_property OUTPUT_VALUE [format "%08X" $w1] $p_cmd1
    commit_hw_vio [list $p_cmd0 $p_cmd1]
    refresh_hw_vio $vio
    scan [get_property INPUT_VALUE $p_status] "%x" st
    return $st
}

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
    refresh_hw_vio $vio
    scan [get_property INPUT_VALUE $p_status] "%x" st
    set tries 0
    while {(($st >> 23) & 1) && $tries < 20} {
        after 2
        refresh_hw_vio $vio
        scan [get_property INPUT_VALUE $p_status] "%x" st
        incr tries
    }
    set err [expr {($st >> 24) & 0x7}]
    set rd  [get_property INPUT_VALUE $p_rdata]
    return [list $err [format "%08X" $st] $rd]
}

proc dump_256 {tag vio p_cmd0 p_cmd1 p_status p_rdata scl_i sda_i gpio_mask} {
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

puts "=== STEP A: INDIVIDUAL PIN OPEN-DRAIN RECOVERY CHARACTERIZATION ==="
set st_idle [set_gpio $vio $p_cmd0 $p_cmd1 $p_status 15 15 0]
puts [format "IDLE_ALL_HIGHZ: cand=0x%04X low=0x%02X" [expr {$st_idle & 0x1FFF}] [expr {($st_idle >> 13) & 0x7F}]]

set clean_pins {}
for {set p 0} {$p < 13} {incr p} {
    set st_low [set_gpio $vio $p_cmd0 $p_cmd1 $p_status 15 15 [expr {1 << $p}]]
    set st_rel [set_gpio $vio $p_cmd0 $p_cmd1 $p_status 15 15 0]
    set c_low [expr {$st_low & 0x1FFF}]
    set c_rel [expr {$st_rel & 0x1FFF}]
    set bit_low [expr {($c_low >> $p) & 1}]
    set bit_rel [expr {($c_rel >> $p) & 1}]
    puts [format "  pin %2d (%-3s): while_pulled_low=%d (cand=0x%04X, low=0x%02X)  after_release=%d (cand=0x%04X, low=0x%02X)" \
        $p [lindex $pin_names $p] $bit_low $c_low [expr {($st_low >> 13) & 0x7F}] $bit_rel $c_rel [expr {($st_rel >> 13) & 0x7F}]]
    if {$bit_low == 0 && $bit_rel == 1} {
        lappend clean_pins $p
    }
}
puts "CLEAN_OPEN_DRAIN_PINS ([llength $clean_pins]): $clean_pins"

puts "=== STEP B1: SCANNING CLEAN PAIRS WITH MOD_SEL=HighZ (mask=0) ==="
set real_hits {}
set qsfp_found 0
set q_m 13
set q_scl 0
set q_sda 0

foreach scl $clean_pins {
    foreach sda $clean_pins {
        if {$scl == $sda} continue
        lassign [manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $scl $sda 0 0 0x50 0x00 0x00 1] e50 st50 rd50
        if {$e50 == 0} {
            lassign [manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $scl $sda 0 0 0x7C 0x00 0x00 0] e7c st7c _
            if {$e7c != 0} {
                puts [format "  REAL_I2C_HIT (mask=0): SCL=%s(%d) SDA=%s(%d) rd0..3=0x%s (0x7C NACK err=%d)" \
                    [lindex $pin_names $scl] $scl [lindex $pin_names $sda] $sda $rd50 $e7c]
                lappend real_hits [list 13 $scl $sda $rd50]
                scan $rd50 "%x" rv
                set b0 [expr {($rv >> 24) & 0xFF}]
                if {$b0 == 0x11 || $b0 == 0x0D || $b0 == 0x0C} {
                    set qsfp_found 1; set q_m 13; set q_scl $scl; set q_sda $sda
                }
            }
        }
    }
}

if {!$qsfp_found} {
    puts "=== STEP B2: SCANNING CLEAN TRIPLES (m_low, scl, sda) ==="
    foreach m $clean_pins {
        if {$qsfp_found} break
        set mask [expr {1 << $m}]
        set_gpio $vio $p_cmd0 $p_cmd1 $p_status 15 15 $mask
        after 5
        foreach scl $clean_pins {
            if {$scl == $m || $qsfp_found} continue
            foreach sda $clean_pins {
                if {$sda == $m || $sda == $scl || $qsfp_found} continue
                lassign [manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $scl $sda $mask 0 0x50 0x00 0x00 1] e50 st50 rd50
                if {$e50 == 0} {
                    lassign [manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $scl $sda $mask 0 0x7C 0x00 0x00 0] e7c st7c _
                    if {$e7c != 0} {
                        puts [format "  REAL_I2C_HIT (MOD_SEL_L=%s(%d)): SCL=%s(%d) SDA=%s(%d) rd0..3=0x%s" \
                            [lindex $pin_names $m] $m [lindex $pin_names $scl] $scl [lindex $pin_names $sda] $sda $rd50]
                        lappend real_hits [list $m $scl $sda $rd50]
                        scan $rd50 "%x" rv
                        set b0 [expr {($rv >> 24) & 0xFF}]
                        if {$b0 == 0x11 || $b0 == 0x0D || $b0 == 0x0C} {
                            set qsfp_found 1; set q_m $m; set q_scl $scl; set q_sda $sda
                        }
                    }
                }
            }
        }
    }
}

if {$qsfp_found} {
    set base_mask [expr {$q_m < 13 ? (1 << $q_m) : 0}]
    puts "=== CONFIRMED QSFP28 I2C BUS: MOD_SEL_L=[expr {$q_m < 13 ? [lindex $pin_names $q_m] : {TIED_LOW}}] SCL=[lindex $pin_names $q_scl] SDA=[lindex $pin_names $q_sda] ==="

    set_gpio $vio $p_cmd0 $p_cmd1 $p_status $q_scl $q_sda $base_mask
    after 100
    dump_256 "QSFP_LPMODE_HIGH_DEFAULT" $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $base_mask

    set reset_idx -1
    set lpmode_idx -1
    foreach p $clean_pins {
        if {$p == $q_m || $p == $q_scl || $p == $q_sda} continue
        set test_mask [expr {$base_mask | (1 << $p)}]
        set st_gpio [set_gpio $vio $p_cmd0 $p_cmd1 $p_status $q_scl $q_sda $test_mask]
        after 350
        lassign [manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $test_mask 0 0x50 0   0x00 1] e0  s0  r0
        lassign [manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $test_mask 0 0x50 34  0x00 0] e34 s34 r34
        lassign [manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $test_mask 0 0x50 42  0x00 0] e42 s42 r42
        lassign [manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $test_mask 0 0x50 50  0x00 0] e50 s50 r50
        puts [format "PIN_TEST p=%2d (%-3s) low: st=0x%08X e0=%d b0..3=0x%s rx12=0x%s tx_bias12=0x%s tx_pwr12=0x%s" \
            $p [lindex $pin_names $p] $st_gpio $e0 $r0 $r34 $r42 $r50]

        if {$e0 != 0} {
            set reset_idx $p
            set_gpio $vio $p_cmd0 $p_cmd1 $p_status $q_scl $q_sda $base_mask
            after 650
        } else {
            scan $r42 "%x" bias_v
            scan $r50 "%x" txp_v
            if {$bias_v > 0 || $txp_v > 0} {
                set lpmode_idx $p
            }
            set_gpio $vio $p_cmd0 $p_cmd1 $p_status $q_scl $q_sda $base_mask
            after 150
        }
    }

    puts "PIN_ID_SUMMARY: reset_idx=$reset_idx lpmode_idx=$lpmode_idx"
    set active_mask $base_mask
    if {$lpmode_idx >= 0} {
        set active_mask [expr {$base_mask | (1 << $lpmode_idx)}]
        puts "ASSERTING HARDWARE LP_MODE=0 ON PIN [lindex $pin_names $lpmode_idx]"
    }
    set_gpio $vio $p_cmd0 $p_cmd1 $p_status $q_scl $q_sda $active_mask
    after 650
    dump_256 "QSFP_HW_LPMODE_LOW" $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $active_mask

    manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $active_mask 1 0x50 86 0x00 1
    manual_i2c $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $active_mask 1 0x50 93 0x01 0
    after 650
    dump_256 "QSFP_SW_HIGHPOWER_TXEN" $vio $p_cmd0 $p_cmd1 $p_status $p_rdata $q_scl $q_sda $active_mask
}

puts "TOTAL_REAL_HITS: [llength $real_hits]"
close_hw_target
disconnect_hw_server
close_hw_manager
exit
