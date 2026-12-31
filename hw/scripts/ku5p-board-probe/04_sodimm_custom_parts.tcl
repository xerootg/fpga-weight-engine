proc setp {ip args} { foreach {k v} $args { if {[catch {set_property $k $v $ip} e]} { puts "  SET $k=$v FAIL: [string map {\n { | }} [string range $e 0 400]]" } else { puts "  SET $k=$v ok" } } }
proc show {ip} {
  set out {}
  foreach prop {C0.DDR4_MemoryType C0.DDR4_MemoryPart C0.DDR4_DataWidth C0.DDR4_Slot C0.DDR4_Clamshell C0.DDR4_TimePeriod C0.DDR4_AxiAddressWidth C0.DDR4_ROW_WIDTH C0.DDR4_RANK_WIDTH C0.DDR4_CS_WIDTH C0.DDR4_CKE_WIDTH C0.DDR4_ODT_WIDTH C0.DDR4_CK_WIDTH C0.DDR4_ADDR_WIDTH C0.DDR4_DQ_WIDTH C0.DDR4_DQS_WIDTH C0.DDR4_DM_WIDTH C0.DDR4_MEM_DENSITY C0.DDR4_StackHeight LR_WIDTH C0.DDR4_AXI_ADDR_WIDTH C0.DDR4_CA_MIRROR} {
    if {![catch {set v [get_property CONFIG.$prop $ip]}]} { lappend out "[lindex [split $prop .] end]=$v" } }
  puts "  STATE [join $out { }]"
  if {[catch {validate_ip $ip} e]} { puts "  VALIDATE_FAIL: [lindex [split $e \n] 0]" } else { puts "  VALIDATE_OK" }
  set ok {}
  foreach tp {750 833 938 1071 1250} { if {![catch {set_property CONFIG.C0.DDR4_TimePeriod $tp $ip}]} { lappend ok $tp } }
  puts "  TP_ACCEPTED {$ok}"
}
create_project -in_memory -part xcku5p-ffvb676-2-e
create_ip -name ddr4 -vendor xilinx.com -library ip -version 2.2 -module_name ddr4_t
set ip [get_ips ddr4_t]
setp $ip CONFIG.C0.DDR4_AxiSelection true CONFIG.C0.DDR4_TimePeriod 1250
puts "=== LOAD valid custom CSV"
setp $ip CONFIG.C0.DDR4_isCustom true CONFIG.C0.DDR4_CustomParts $::env(PROBE_DIR)/cp_ok.csv
if {[catch {set_property CONFIG.C0.DDR4_MemoryPart NOPE $ip} e]} { puts "CUSTOM_PARTS_LOADED: [string range [string map {\n { }} $e] 0 600]" }
set tests {
 {sodimm_custom_32GB_2Rx8_16Gb_1slot {C0.DDR4_MemoryType SODIMMs C0.DDR4_MemoryPart CUSTOM_SODIMM_2Rx8_16Gb_32GB C0.DDR4_DataWidth 64 C0.DDR4_Slot Single C0.DDR4_TimePeriod 938}}
 {sodimm_custom_32GB_2Rx8_16Gb_2slot {C0.DDR4_Slot Dual}}
 {sodimm_custom_16GB_1Rx8_16Gb_1slot {C0.DDR4_Slot Single C0.DDR4_TimePeriod 1250 C0.DDR4_MemoryPart CUSTOM_SODIMM_1Rx8_16Gb_16GB C0.DDR4_TimePeriod 833}}
 {sodimm_custom_16GB_1Rx8_16Gb_2slot {C0.DDR4_Slot Dual}}
 {comp_custom_16Gb_x8_mono_64 {C0.DDR4_Slot Single C0.DDR4_TimePeriod 1250 C0.DDR4_MemoryType Components C0.DDR4_MemoryPart CUSTOM_16Gb_x8_mono C0.DDR4_DataWidth 64 C0.DDR4_TimePeriod 750}}
 {comp_custom_32Gb_x8_TwinDie_2R_64 {C0.DDR4_TimePeriod 1250 C0.DDR4_MemoryPart CUSTOM_32Gb_x8_DDP_2R C0.DDR4_DataWidth 64 C0.DDR4_TimePeriod 938}}
 {comp_custom_32Gb_x8_TwinDie_2R_clam {C0.DDR4_Clamshell true}}
 {comp_custom_16Gb_x16_mono_64 {C0.DDR4_Clamshell false C0.DDR4_TimePeriod 1250 C0.DDR4_MemoryPart CUSTOM_16Gb_x16_mono C0.DDR4_DataWidth 64 C0.DDR4_TimePeriod 750}}
 {udimm_memdown_custom_2Rx8_16Gb_64 {C0.DDR4_TimePeriod 1250 C0.DDR4_MemoryType UDIMMs C0.DDR4_MemoryPart CUSTOM_UDIMM_2Rx8_16Gb_32GB C0.DDR4_DataWidth 64 C0.DDR4_TimePeriod 938}}
 {rdimm_custom_64GB_2Rx4_16Gb {C0.DDR4_TimePeriod 1250 C0.DDR4_MemoryType RDIMMs C0.DDR4_MemoryPart CUSTOM_RDIMM_2Rx4_16Gb_64GB C0.DDR4_DataWidth 72 C0.DDR4_TimePeriod 938}}
 {rdimm_custom_128GB_2S2Rx4_16Gb_3DS {C0.DDR4_MemoryPart CUSTOM_RDIMM_2S2Rx4_16Gb_128GB}}
 {rdimm_custom_128GB_dual {C0.DDR4_Slot Dual}}
 {lrdimm_custom_128GB_4Rx4_16Gb {C0.DDR4_Slot Single C0.DDR4_TimePeriod 1250 C0.DDR4_MemoryType LRDIMMs C0.DDR4_MemoryPart CUSTOM_LRDIMM_4Rx4_16Gb_128GB C0.DDR4_DataWidth 72 C0.DDR4_TimePeriod 833}}
 {lrdimm_custom_128GB_dual {C0.DDR4_Slot Dual}}
}
foreach t $tests {
  lassign $t name d
  puts "=== CFG $name"
  set args {}
  foreach {k v} $d { lappend args CONFIG.$k $v }
  setp $ip {*}$args
  show $ip
}
puts "=== INVALID CSVs (expect rejection, want the reason)"
foreach f {cp_CUSTOM_16Gb_x4_mono.csv cp_CUSTOM_SODIMM_2Rx8_32Gb_row18_64GB.csv cp_CUSTOM_SODIMM_4Rx8_16Gb_64GB.csv} {
  puts "--- $f"
  setp $ip CONFIG.C0.DDR4_Slot Single CONFIG.C0.DDR4_TimePeriod 1250 CONFIG.C0.DDR4_MemoryType SODIMMs CONFIG.C0.DDR4_CustomParts $::env(PROBE_DIR)/$f
  if {[catch {set_property CONFIG.C0.DDR4_MemoryPart NOPE $ip} e]} { puts "  PARTS NOW: [string range [string map {\n { }} $e] 0 500]" }
}
puts "=== PORT LIST for custom SODIMM 2Rx8 dual slot"
setp $ip CONFIG.C0.DDR4_CustomParts $::env(PROBE_DIR)/cp_ok.csv CONFIG.C0.DDR4_MemoryType SODIMMs CONFIG.C0.DDR4_MemoryPart CUSTOM_SODIMM_2Rx8_16Gb_32GB CONFIG.C0.DDR4_DataWidth 64 CONFIG.C0.DDR4_Slot Dual CONFIG.C0.DDR4_TimePeriod 1250
show $ip
if {[catch {generate_target instantiation_template [get_files -of_objects [get_ips ddr4_t] -filter {FILE_TYPE == IP}]} e]} { puts "GEN_FAIL $e" }
foreach ff [glob -nocomplain -directory $::env(PROBE_DIR) -types f .gen/*/*/*/ddr4_t/ddr4_t.veo .gen/*/*/*/*/ddr4_t/ddr4_t.veo .srcs/*/*/ddr4_t/ddr4_t.veo] { puts "VEO $ff"; set fh [open $ff]; set txt [read $fh]; close $fh; foreach l [split $txt \n] { if {[regexp {\.(c0_ddr4_|c0_sys_clk|sys_rst)} $l]} { puts "PORT [string trim $l]" } } }
puts "=== DONE"
