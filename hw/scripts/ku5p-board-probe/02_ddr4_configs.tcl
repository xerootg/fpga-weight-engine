proc attempt {script} { if {[catch {uplevel 1 $script} e]} { puts "ERR: $e" } }
proc setp {ip args} { foreach {k v} $args { if {[catch {set_property $k $v $ip} e]} { puts "  SET $k=$v FAIL: [lindex [split $e \n] 0]" } else { puts "  SET $k=$v ok" } } }
proc show {ip} {
  foreach prop {C0.DDR4_MemoryType C0.DDR4_MemoryPart C0.DDR4_DataWidth C0.DDR4_Clamshell C0.DDR4_Slot C0.DDR4_Ecc C0.DDR4_TimePeriod C0.DDR4_InputClockPeriod C0.DDR4_CasLatency C0.DDR4_CasWriteLatency C0.DDR4_AxiDataWidth C0.DDR4_AxiAddressWidth C0.DDR4_isCustom C0.DDR4_ROW_WIDTH C0.DDR4_RANK_WIDTH C0.DDR4_CS_WIDTH C0.DDR4_CKE_WIDTH C0.DDR4_ODT_WIDTH C0.DDR4_CK_WIDTH C0.DDR4_ADDR_WIDTH C0.DDR4_DQ_WIDTH C0.DDR4_DQS_WIDTH C0.DDR4_DM_WIDTH C0.DDR4_MEM_DENSITY C0.DDR4_StackHeight LR_WIDTH C0.DDR4_AXI_ADDR_WIDTH C0.DDR4_CA_MIRROR C0.DDR4_MEM_COMP_WIDTH C0.DDR4_MEM_DEVICE_WIDTH} {
    if {![catch {set v [get_property CONFIG.$prop $ip]}]} { puts "  $prop=$v" }
  }
  if {[catch {validate_ip $ip} e]} { puts "  VALIDATE_FAIL: [lindex [split $e \n] 0]" } else { puts "  VALIDATE_OK" }
}
proc tprange {ip} {
  # probe accepted TimePeriod values
  set ok {}
  foreach tp {625 682 750 833 938 1071 1250 1600} { if {![catch {set_property CONFIG.C0.DDR4_TimePeriod $tp $ip}]} { lappend ok $tp } }
  puts "  TIMEPERIOD_ACCEPTED {$ok}"
  if {[catch {set_property CONFIG.C0.DDR4_TimePeriod 625 $ip} e]} { puts "  TP625: [lindex [split $e \n] 0]" }
}
create_project -in_memory -part xcku5p-ffvb676-2-e
create_ip -name ddr4 -vendor xilinx.com -library ip -version 2.2 -module_name ddr4_test
set ip [get_ips ddr4_test]
puts "IPDEF [get_property IPDEF $ip]"
setp $ip CONFIG.C0.DDR4_AxiSelection true CONFIG.C0.DDR4_TimePeriod 1250
foreach mt {Components SODIMMs UDIMMs RDIMMs LRDIMMs} {
  setp $ip CONFIG.C0.DDR4_MemoryType $mt
  if {[catch {set_property CONFIG.C0.DDR4_MemoryPart NOPE $ip} e]} { puts "PARTS_$mt: [lindex [split $e \n] 0]" }
  if {[catch {set_property CONFIG.C0.DDR4_DataWidth 999 $ip} e]} { puts "WIDTHS_$mt: [lindex [split $e \n] 0]" }
}
set tests {
 {comp_x8_8Gb_1R_72         {C0.DDR4_MemoryType Components C0.DDR4_MemoryPart MT40A1G8WE-075E C0.DDR4_DataWidth 72 C0.DDR4_Clamshell false C0.DDR4_TimePeriod 750}}
 {comp_x8_8Gb_clam_72       {C0.DDR4_Clamshell true}}
 {comp_x8_8Gb_clam_72_750   {C0.DDR4_TimePeriod 750}}
 {comp_x16_8Gb_1R_72        {C0.DDR4_Clamshell false C0.DDR4_MemoryPart MT40A512M16HA-083E C0.DDR4_DataWidth 72 C0.DDR4_TimePeriod 833}}
 {comp_x16_8Gb_clam_72      {C0.DDR4_Clamshell true}}
 {comp_x16_8Gb_clam_64      {C0.DDR4_DataWidth 64}}
 {comp_x4_4Gb_1R_32         {C0.DDR4_Clamshell false C0.DDR4_MemoryPart MT40A1G4RH-075E C0.DDR4_DataWidth 32 C0.DDR4_TimePeriod 750}}
 {comp_x4_4Gb_1R_64         {C0.DDR4_DataWidth 64}}
 {comp_x4_4Gb_1R_72         {C0.DDR4_DataWidth 72}}
 {comp_x4_4Gb_clam_32       {C0.DDR4_DataWidth 32 C0.DDR4_Clamshell true}}
 {comp_x4_4Gb_clam_16       {C0.DDR4_DataWidth 16 C0.DDR4_Clamshell true}}
 {comp_x8_16GbDDP_2R_72     {C0.DDR4_Clamshell false C0.DDR4_TimePeriod 938 C0.DDR4_MemoryPart MT40A2G8FSE-083E C0.DDR4_DataWidth 72}}
 {comp_x8_16GbDDP_2R_72_833 {C0.DDR4_TimePeriod 833}}
 {comp_x8_16GbDDP_2R_clam   {C0.DDR4_Clamshell true}}
 {comp_x4_16GbDDP_2R_32     {C0.DDR4_Clamshell false C0.DDR4_MemoryPart MT40A4G4FSE-083E C0.DDR4_DataWidth 32 C0.DDR4_TimePeriod 938}}
 {sodimm_16GB_2Rx8_64       {C0.DDR4_TimePeriod 1250 C0.DDR4_MemoryType SODIMMs C0.DDR4_MemoryPart MTA16ATF2G64HZ-2G3 C0.DDR4_DataWidth 64 C0.DDR4_TimePeriod 833}}
 {sodimm_dual               {C0.DDR4_Slot Dual}}
 {sodimm_dual_938           {C0.DDR4_TimePeriod 938 C0.DDR4_Slot Dual}}
 {udimm_16GB_2Rx8_72        {C0.DDR4_Slot Single C0.DDR4_TimePeriod 1250 C0.DDR4_MemoryType UDIMMs C0.DDR4_MemoryPart MTA18ASF2G72AZ-2G3 C0.DDR4_DataWidth 72 C0.DDR4_Ecc true C0.DDR4_TimePeriod 833}}
 {rdimm_32GB_2Rx4_72        {C0.DDR4_TimePeriod 1250 C0.DDR4_MemoryType RDIMMs C0.DDR4_MemoryPart MTA36ASF4G72PZ-2G3 C0.DDR4_DataWidth 72 C0.DDR4_Ecc true C0.DDR4_TimePeriod 833}}
 {rdimm_64GB_3DS2           {C0.DDR4_TimePeriod 1250 C0.DDR4_MemoryPart M393A8K40B21-CTC C0.DDR4_TimePeriod 833}}
 {rdimm_128GB_3DS4          {C0.DDR4_TimePeriod 1250 C0.DDR4_MemoryPart M393AAK40B41-CTC C0.DDR4_TimePeriod 833}}
 {rdimm_128GB_3DS4_dual     {C0.DDR4_Slot Dual}}
 {rdimm_128GB_3DS4_dual_938 {C0.DDR4_TimePeriod 938 C0.DDR4_Slot Dual}}
 {rdimm_128GB_3DS4_noecc64  {C0.DDR4_Slot Single C0.DDR4_Ecc false C0.DDR4_DataWidth 64}}
 {lrdimm_32GB_4R_72         {C0.DDR4_TimePeriod 1250 C0.DDR4_MemoryType LRDIMMs C0.DDR4_MemoryPart MTA72ASS4G72LZ-2G3 C0.DDR4_DataWidth 72 C0.DDR4_Ecc true C0.DDR4_TimePeriod 833}}
 {lrdimm_dual               {C0.DDR4_Slot Dual}}
 {lrdimm_dual_938           {C0.DDR4_TimePeriod 938 C0.DDR4_Slot Dual}}
 {custom_16Gb_x8_1R_72      {C0.DDR4_Slot Single C0.DDR4_TimePeriod 1250 C0.DDR4_MemoryType Components C0.DDR4_isCustom true C0.DDR4_CustomParts $::env(PROBE_DIR)/custom_parts.csv C0.DDR4_MemoryPart CUSTOM_16Gb_x8_mono C0.DDR4_DataWidth 72 C0.DDR4_Ecc false C0.DDR4_TimePeriod 750}}
 {custom_16Gb_x8_clam_72    {C0.DDR4_Clamshell true}}
 {custom_16Gb_x16_1R_72     {C0.DDR4_Clamshell false C0.DDR4_MemoryPart CUSTOM_16Gb_x16_mono C0.DDR4_DataWidth 72}}
 {custom_16Gb_x16_clam_72   {C0.DDR4_Clamshell true}}
 {custom_16Gb_x4_1R_32      {C0.DDR4_Clamshell false C0.DDR4_MemoryPart CUSTOM_16Gb_x4_mono C0.DDR4_DataWidth 32}}
 {custom_16Gb_x4_1R_72      {C0.DDR4_DataWidth 72}}
 {custom_16Gb_x4_clam_32    {C0.DDR4_DataWidth 32 C0.DDR4_Clamshell true}}
 {custom_32Gb_x8_DDP_2R_72  {C0.DDR4_Clamshell false C0.DDR4_MemoryPart CUSTOM_32Gb_x8_DDP_2R C0.DDR4_DataWidth 72}}
 {custom_32Gb_x8_DDP_2R_clam {C0.DDR4_Clamshell true}}
 {custom_udimm_memdown_2Rx8_16Gb_64 {C0.DDR4_Clamshell false C0.DDR4_TimePeriod 1250 C0.DDR4_MemoryType UDIMMs C0.DDR4_MemoryPart CUSTOM_UDIMM_2Rx8_16Gb_32GB C0.DDR4_DataWidth 64 C0.DDR4_TimePeriod 833}}
 {custom_udimm_memdown_2Rx8_16Gb_72 {C0.DDR4_DataWidth 72 C0.DDR4_Ecc true}}
 {custom_rdimm_2Rx4_16Gb_64GB {C0.DDR4_TimePeriod 1250 C0.DDR4_MemoryType RDIMMs C0.DDR4_MemoryPart CUSTOM_RDIMM_2Rx4_16Gb_64GB C0.DDR4_DataWidth 72 C0.DDR4_Ecc true C0.DDR4_TimePeriod 833}}
 {custom_rdimm_2S2Rx4_16Gb_3DS_128GB {C0.DDR4_MemoryPart CUSTOM_RDIMM_2S2Rx4_16Gb_128GB}}
 {custom_lrdimm_4Rx4_16Gb_128GB {C0.DDR4_TimePeriod 1250 C0.DDR4_MemoryType LRDIMMs C0.DDR4_MemoryPart CUSTOM_LRDIMM_4Rx4_16Gb_128GB C0.DDR4_DataWidth 72 C0.DDR4_TimePeriod 833}}
}
foreach t $tests {
  lassign $t name d
  puts "=== CFG $name"
  set args {}
  foreach {k v} $d { lappend args CONFIG.$k $v }
  setp $ip {*}$args
  show $ip
  tprange $ip
}
puts "=== DONE"

