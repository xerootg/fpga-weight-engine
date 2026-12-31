# Probe 6: 64 GB 4Rx4 8 Gb DDP LRDIMM (MTA72ASS8G72LZ-2G3 class, PC4-2666V sticks run at the IP's rate) on XCKU5P
proc setp {ip args} { foreach {k v} $args { if {[catch {set_property $k $v $ip} e]} { puts "  SET $k=$v FAIL: [lindex [split $e \n] 0]" } else { puts "  SET $k=$v ok" } } }
proc show {ip} {
  set l {}
  foreach prop {C0.DDR4_MemoryType C0.DDR4_MemoryPart C0.DDR4_DataWidth C0.DDR4_Slot C0.DDR4_Ecc C0.DDR4_TimePeriod C0.DDR4_InputClockPeriod C0.DDR4_AxiDataWidth C0.DDR4_AxiAddressWidth C0.DDR4_AXI_ADDR_WIDTH C0.DDR4_ROW_WIDTH C0.DDR4_RANK_WIDTH C0.DDR4_CS_WIDTH C0.DDR4_CKE_WIDTH C0.DDR4_ODT_WIDTH C0.DDR4_CK_WIDTH C0.DDR4_ADDR_WIDTH C0.DDR4_DQ_WIDTH C0.DDR4_DQS_WIDTH C0.DDR4_DM_WIDTH C0.DDR4_MEM_DENSITY C0.DDR4_StackHeight C0.DDR4_MEM_COMP_WIDTH C0.DDR4_MEM_DEVICE_WIDTH} {
    if {![catch {set v [get_property CONFIG.$prop $ip]}]} { lappend l "[string range $prop 8 end]=$v" }
  }
  puts "  STATE [join $l { }]"
  if {[catch {validate_ip $ip} e]} { puts "  VALIDATE_FAIL: [lindex [split $e \n] 0]" } else { puts "  VALIDATE_OK" }
}
proc tprange {ip} { set ok {}; foreach tp {625 682 750 833 938 1071 1250 1600} { if {![catch {set_property CONFIG.C0.DDR4_TimePeriod $tp $ip}]} { lappend ok $tp } }; puts "  TIMEPERIOD_ACCEPTED {$ok}" }
create_project -in_memory -part xcku5p-ffvb676-2-e
create_ip -name ddr4 -vendor xilinx.com -library ip -version 2.2 -module_name ddr4_t
set ip [get_ips ddr4_t]
setp $ip CONFIG.C0.DDR4_AxiSelection true CONFIG.C0.DDR4_TimePeriod 1250 CONFIG.C0.DDR4_MemoryType LRDIMMs
if {[catch {set_property CONFIG.C0.DDR4_MemoryPart NOPE $ip} e]} { puts "PARTS_LRDIMMs: [lindex [split $e \n] 0]" }
foreach part {MTA72ASS8G72LZ-2G3 MTA72ASS8G72LZ-2G6D2 M386A8K40BM2-CTD} {
  puts "=== PART $part single"
  setp $ip CONFIG.C0.DDR4_Slot Single CONFIG.C0.DDR4_TimePeriod 1250 CONFIG.C0.DDR4_MemoryPart $part CONFIG.C0.DDR4_DataWidth 72 CONFIG.C0.DDR4_Ecc true
  tprange $ip
  setp $ip CONFIG.C0.DDR4_TimePeriod 833
  foreach w {512 256 64} { setp $ip CONFIG.C0.DDR4_AxiDataWidth $w }
  setp $ip CONFIG.C0.DDR4_AxiDataWidth 512
  show $ip
  puts "=== PART $part dual"
  setp $ip CONFIG.C0.DDR4_TimePeriod 1250 CONFIG.C0.DDR4_Slot Dual
  tprange $ip
  setp $ip CONFIG.C0.DDR4_TimePeriod 938 CONFIG.C0.DDR4_AxiDataWidth 512
  show $ip
  setp $ip CONFIG.C0.DDR4_TimePeriod 833
  show $ip
}
# ui_clk: DDR4 MIG runs the user interface at memory clock / 4
foreach tp {833 938} { puts "UI_CLK_MHZ tp=$tp [expr {1e6/($tp*4.0)}]" }
puts "=== DONE"
