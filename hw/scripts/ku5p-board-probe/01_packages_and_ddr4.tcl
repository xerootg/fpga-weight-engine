proc attempt {script} { if {[catch {uplevel 1 $script} e]} { puts "ERR: $e" } }
set parts {xcku5p-ffvb676-2-e xcku5p-ffvd900-2-e xcku5p-sfvb784-2-e xcku5p-ffva676-2-e}
foreach p $parts {
  puts "=== PART $p"
  attempt {
    create_project -in_memory -part $p
    set_property design_mode PinPlanning [current_fileset]
    open_io_design -name io_1
    set hp [get_iobanks -filter {BANK_TYPE==BT_HIGH_PERFORMANCE}]
    set hd [get_iobanks -filter {BANK_TYPE==BT_HIGH_DENSITY}]
    set mgt [get_iobanks -filter {BANK_TYPE==BT_MGT}]
    puts "HP_BANKS [llength $hp] : $hp"
    puts "HD_BANKS [llength $hd] : $hd"
    puts "MGT_BANKS [llength $mgt] : $mgt"
    foreach b [concat $hp $hd] {
      set pins [get_package_pins -of_objects $b]
      set io [filter $pins {IS_GENERAL_PURPOSE}]
      set funcs [get_property PIN_FUNC $pins]
      array unset bgc
      foreach f $funcs { if {[regexp {_T(\d)[LU]_} $f -> g]} { incr bgc($g) } }
      set bgs {}
      foreach g [lsort [array names bgc]] { lappend bgs "T$g=$bgc($g)" }
      set vrp [llength [lsearch -all -regexp $funcs VRP]]
      set vref [llength [lsearch -all -regexp $funcs VREF]]
      set gc [llength [lsearch -all -regexp $funcs _GC_]]
      set dbc [llength [lsearch -all -regexp $funcs _DBC_]]
      set qbc [llength [lsearch -all -regexp $funcs _QBC_]]
      puts "BANK $b type=[get_property BANK_TYPE $b] pins=[llength $pins] gpio=[llength $io] bytegroupPins={$bgs} VRP=$vrp VREF=$vref GC=$gc DBC=$dbc QBC=$qbc"
      if {$b == 64} { puts "BANK64_FUNCS [lsort $funcs]" }
    }
    foreach b $mgt {
      set pins [get_package_pins -of_objects $b]
      puts "MGTBANK $b pins=[llength $pins] funcs=[lsort -unique [regsub -all {\d+} [get_property PIN_FUNC $pins] N]]"
    }
    puts "MMCM [llength [get_sites -quiet MMCM*]] PLL [llength [get_sites -quiet PLL*]] GTY_CH [llength [get_sites -quiet GTYE4_CHANNEL*]] GTY_COMMON [llength [get_sites -quiet GTYE4_COMMON*]] GTH_CH [llength [get_sites -quiet GTHE4_CHANNEL*]]"
    foreach s [get_sites -quiet GTYE4_COMMON*] { puts "GTYCOMMON $s region=[get_property CLOCK_REGION $s]" }
    foreach s [get_sites -quiet PCIE40E4*] { puts "PCIE4 $s region=[get_property CLOCK_REGION $s]" }
    foreach s [get_sites -quiet CMAC*] { puts "CMAC $s region=[get_property CLOCK_REGION $s]" }
    puts "CLOCK_REGIONS [get_clock_regions]"
    puts "PACKAGE_PINS_TOTAL [llength [get_package_pins]] GPIO_TOTAL [llength [filter [get_package_pins] {IS_GENERAL_PURPOSE}]]"
    foreach pp [get_parts -regexp "xcku5p-[string range $p 7 13].*"] { puts "PARTLIST $pp" }
  }
  attempt { close_project }
}
proc show {ip tag} {
  puts "--- $tag"
  foreach prop {CONFIG.C0.DDR4_MemoryType CONFIG.C0.DDR4_MemoryPart CONFIG.C0.DDR4_DataWidth CONFIG.C0.DDR4_Clamshell CONFIG.C0.DDR4_Slot CONFIG.C0.DDR4_Ecc CONFIG.C0.DDR4_TimePeriod CONFIG.C0.DDR4_InputClockPeriod CONFIG.C0.DDR4_CasLatency CONFIG.C0.DDR4_CasWriteLatency CONFIG.C0.DDR4_AxiDataWidth CONFIG.C0.DDR4_AxiAddressWidth CONFIG.C0.StackHeight CONFIG.C0.DDR4_ChipSelect CONFIG.C0.DDR4_isCustom CONFIG.C0.DDR4_CustomParts} {
    if {[catch {set v [get_property $prop $ip]} e]} { set v "ERR" }
    if {[catch {set av [list_property_value $prop $ip]} e]} { set av "-" }
    puts "  $prop = $v   allowed={$av}"
  }
  foreach mp {C0.DDR4_ROW_WIDTH C0.DDR4_RANK_WIDTH C0.DDR4_CS_WIDTH C0.DDR4_CKE_WIDTH C0.DDR4_ODT_WIDTH C0.DDR4_CK_WIDTH C0.DDR4_ADDR_WIDTH C0.DDR4_DQ_WIDTH C0.DDR4_DQS_WIDTH C0.DDR4_DM_WIDTH C0.DDR4_MEM_DENSITY C0.DDR4_StackHeight LR_WIDTH C0.DDR4_AXI_ADDR_WIDTH C0.DDR4_CA_MIRROR C0.DDR4_MEM_COMP_WIDTH C0.DDR4_MEM_DEVICE_WIDTH} {
    if {![catch {set v [get_property CONFIG.$mp $ip]}]} { puts "  MODELPARAM $mp = $v" }
  }
}
proc cfg {ip tag args} {
  puts "=== CFG $tag : $args"
  if {[catch {set_property -dict $args $ip} e]} { puts "SET_FAIL: $e" }
  show $ip $tag
  if {[catch {validate_ip $ip} e]} { puts "VALIDATE_FAIL: $e" } else { puts "VALIDATE_OK" }
}
foreach p {xcku5p-ffvb676-2-e xcku5p-ffvd900-2-e} {
puts "=== IPPROBE $p"
attempt {
  create_project -in_memory -part $p
  create_ip -name ddr4 -vendor xilinx.com -library ip -version 2.2 -module_name ddr4_test
  set ip [get_ips ddr4_test]
  puts "IPDEF [get_property IPDEF $ip]"
  puts "=== ALL CONFIG"
  foreach prop [list_property $ip CONFIG.*] { puts "PROP $prop = [get_property $prop $ip]" }
  foreach mt {Components SODIMMs UDIMMs RDIMMs LRDIMMs} {
    attempt { set_property CONFIG.C0.DDR4_MemoryType $mt $ip }
    puts "PARTS_$mt [list_property_value CONFIG.C0.DDR4_MemoryPart $ip]"
  }
  cfg $ip comp_x8_1R_64 CONFIG.C0.DDR4_MemoryType Components CONFIG.C0.DDR4_MemoryPart MT40A1G8WE-075E CONFIG.C0.DDR4_DataWidth 64 CONFIG.C0.DDR4_TimePeriod 750 CONFIG.C0.DDR4_AxiSelection true
  cfg $ip comp_x8_1R_72 CONFIG.C0.DDR4_DataWidth 72
  cfg $ip comp_x8_1R_80 CONFIG.C0.DDR4_DataWidth 80
  cfg $ip comp_x8_clam_64 CONFIG.C0.DDR4_DataWidth 64 CONFIG.C0.DDR4_Clamshell true
  cfg $ip comp_x8_clam_72 CONFIG.C0.DDR4_DataWidth 72 CONFIG.C0.DDR4_Clamshell true
  cfg $ip comp_x8_clam_80 CONFIG.C0.DDR4_DataWidth 80 CONFIG.C0.DDR4_Clamshell true
  cfg $ip comp_x16_8Gb_clam_64 CONFIG.C0.DDR4_MemoryPart MT40A512M16HA-083E CONFIG.C0.DDR4_DataWidth 64 CONFIG.C0.DDR4_Clamshell true CONFIG.C0.DDR4_TimePeriod 833
  cfg $ip comp_x16_8Gb_clam_80 CONFIG.C0.DDR4_DataWidth 80 CONFIG.C0.DDR4_Clamshell true
  cfg $ip comp_x4_8Gb_1R_32 CONFIG.C0.DDR4_MemoryPart MT40A2G4WE-075E CONFIG.C0.DDR4_DataWidth 32 CONFIG.C0.DDR4_Clamshell false CONFIG.C0.DDR4_TimePeriod 750
  cfg $ip comp_x4_clam_32 CONFIG.C0.DDR4_Clamshell true
  cfg $ip comp_x4_1R_64 CONFIG.C0.DDR4_Clamshell false CONFIG.C0.DDR4_DataWidth 64
  cfg $ip comp_x8_16GbDDP_2R_64 CONFIG.C0.DDR4_MemoryPart MT40A2G8FSE-083E CONFIG.C0.DDR4_DataWidth 64 CONFIG.C0.DDR4_Clamshell false CONFIG.C0.DDR4_TimePeriod 833
  cfg $ip comp_x8_16GbDDP_2R_clam CONFIG.C0.DDR4_Clamshell true
  cfg $ip sodimm_16GB_2Rx8_64 CONFIG.C0.DDR4_MemoryType SODIMMs CONFIG.C0.DDR4_MemoryPart MTA16ATF2G64HZ-2G3 CONFIG.C0.DDR4_DataWidth 64 CONFIG.C0.DDR4_Clamshell false CONFIG.C0.DDR4_TimePeriod 833
  cfg $ip sodimm_dualslot CONFIG.C0.DDR4_Slot Dual
  cfg $ip udimm_16GB_2Rx8_72 CONFIG.C0.DDR4_MemoryType UDIMMs CONFIG.C0.DDR4_MemoryPart MTA18ASF2G72AZ-2G3 CONFIG.C0.DDR4_DataWidth 72 CONFIG.C0.DDR4_Slot Single CONFIG.C0.DDR4_Ecc true
  cfg $ip rdimm_32GB_2Rx4 CONFIG.C0.DDR4_MemoryType RDIMMs CONFIG.C0.DDR4_MemoryPart MTA36ASF4G72PZ-2G3 CONFIG.C0.DDR4_DataWidth 72 CONFIG.C0.DDR4_Ecc true CONFIG.C0.DDR4_TimePeriod 833
  cfg $ip rdimm_64GB_3DS2 CONFIG.C0.DDR4_MemoryPart M393A8K40B21-CTC
  cfg $ip rdimm_128GB_3DS4 CONFIG.C0.DDR4_MemoryPart M393AAK40B41-CTC
  cfg $ip rdimm_128GB_3DS4_noecc CONFIG.C0.DDR4_Ecc false CONFIG.C0.DDR4_DataWidth 64
  cfg $ip rdimm_128GB_dualslot CONFIG.C0.DDR4_Slot Dual CONFIG.C0.DDR4_DataWidth 72 CONFIG.C0.DDR4_Ecc true
  cfg $ip lrdimm_32GB_4R CONFIG.C0.DDR4_MemoryType LRDIMMs CONFIG.C0.DDR4_MemoryPart MTA72ASS4G72LZ-2G3 CONFIG.C0.DDR4_Slot Single CONFIG.C0.DDR4_DataWidth 72 CONFIG.C0.DDR4_TimePeriod 833
  cfg $ip lrdimm_dualslot CONFIG.C0.DDR4_Slot Dual
  # custom parts: 16Gb monolithic x8 (row 17), 16Gb x16 (row 17), 16Gb x4 (row 18? => A17), 32Gb x4 row 18
  set c16x8 "CustomPart_DDR4_16Gb_x8;CustomPart_Part__type Components;CustomPart_Rank 1;CustomPart_StackHeight 1;CustomPart_CA__Mirror 0;CustomPart_Data__mask 1;CustomPart_Address__width 17;CustomPart_Row__width 17;CustomPart_Column__width 10;CustomPart_Bank__width 2;CustomPart_Bank__group__width 2;CustomPart_CS__width 1;CustomPart_CKE__width 1;CustomPart_ODT__width 1;CustomPart_CK__width 1;CustomPart_Memory__speed__grade 075E;CustomPart_Memory__density 16Gb;CustomPart_Component__density 16Gb;CustomPart_Memory__device__width 8;CustomPart_Memory__component__width 8;CustomPart_Data__bits__per__strobe 8;CustomPart_IO__Voltages 1.2V;CustomPart_Data__widths 8,16,24,32,40,48,56,64,72;CustomPart_Min__period 750;CustomPart_Max__period 1600;CustomPart_Model__speed__grade DDR4_750_Timing"
  puts "=== CUSTOM PART attempt (format guess; CustomParts CSV path is the official route)"
  attempt { puts "CustomParts allowed: [list_property_value CONFIG.C0.DDR4_CustomParts $ip]" }
  attempt { puts "isCustom allowed: [list_property_value CONFIG.C0.DDR4_isCustom $ip]" }
  cfg $ip custom_try CONFIG.C0.DDR4_MemoryType Components CONFIG.C0.DDR4_Slot Single CONFIG.C0.DDR4_Ecc false CONFIG.C0.DDR4_DataWidth 64 CONFIG.C0.DDR4_isCustom true CONFIG.C0.DDR4_CustomParts $::env(PROBE_DIR)/custom_parts.csv CONFIG.C0.DDR4_MemoryPart CUSTOM_16Gb_x8_mono
  cfg $ip custom_16Gb_x8_clam_72 CONFIG.C0.DDR4_DataWidth 72 CONFIG.C0.DDR4_Clamshell true
  cfg $ip custom_16Gb_x16_clam_64 CONFIG.C0.DDR4_MemoryPart CUSTOM_16Gb_x16_mono CONFIG.C0.DDR4_DataWidth 64 CONFIG.C0.DDR4_Clamshell true
  cfg $ip custom_16Gb_x4_1R_32 CONFIG.C0.DDR4_MemoryPart CUSTOM_16Gb_x4_mono CONFIG.C0.DDR4_DataWidth 32 CONFIG.C0.DDR4_Clamshell false
  cfg $ip custom_16Gb_x4_clam_32 CONFIG.C0.DDR4_Clamshell true
  cfg $ip custom_32Gb_x8_2R_DDP_64 CONFIG.C0.DDR4_MemoryPart CUSTOM_32Gb_x8_DDP_2R CONFIG.C0.DDR4_DataWidth 64 CONFIG.C0.DDR4_Clamshell false
  # time period range per config to extract device max data rate
  foreach {tag d} {A {CONFIG.C0.DDR4_MemoryType Components CONFIG.C0.DDR4_isCustom false CONFIG.C0.DDR4_MemoryPart MT40A1G8WE-075E CONFIG.C0.DDR4_DataWidth 64 CONFIG.C0.DDR4_Clamshell false} B {CONFIG.C0.DDR4_Clamshell true} C {CONFIG.C0.DDR4_MemoryPart MT40A2G8FSE-083E CONFIG.C0.DDR4_Clamshell false} D {CONFIG.C0.DDR4_MemoryType SODIMMs CONFIG.C0.DDR4_MemoryPart MTA16ATF2G64HZ-2G3} E {CONFIG.C0.DDR4_MemoryType RDIMMs CONFIG.C0.DDR4_MemoryPart MTA36ASF4G72PZ-2G3 CONFIG.C0.DDR4_DataWidth 72} F {CONFIG.C0.DDR4_MemoryPart M393AAK40B41-CTC} G {CONFIG.C0.DDR4_MemoryType LRDIMMs CONFIG.C0.DDR4_MemoryPart MTA72ASS4G72LZ-2G3}} {
    attempt { set_property -dict $d $ip }
    foreach tp {625 750 833 938 1071 1250} {
      if {[catch {set_property CONFIG.C0.DDR4_TimePeriod $tp $ip} e]} { puts "TP $tag $tp FAIL" } else { puts "TP $tag $tp OK  -> period now [get_property CONFIG.C0.DDR4_TimePeriod $ip]" }
    }
    puts "TP_RANGE $tag [list_property_value CONFIG.C0.DDR4_TimePeriod $ip]"
  }
  close_project
}
}
puts "=== DONE"
