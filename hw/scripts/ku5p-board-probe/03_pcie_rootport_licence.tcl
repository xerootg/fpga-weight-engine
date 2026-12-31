proc attempt {script} { if {[catch {uplevel 1 $script} e]} { puts "ERR: [lindex [split $e \n] 0]" } }
create_project -in_memory -part xcku5p-ffvb676-2-e
puts "=== LICENSE / IPDEFS"
foreach n {xilinx.com:ip:pcie4_uscale_plus:1.3 xilinx.com:ip:xdma:4.1 xilinx.com:ip:axi_pcie3:3.0 xilinx.com:ip:ddr4:2.2 xilinx.com:ip:cmac_usplus:3.1 xilinx.com:ip:aurora_64b66b:12.0 xilinx.com:ip:gtwizard_ultrascale:1.7 xilinx.com:ip:qdma:5.1} {
  set d [get_ipdefs -quiet -all -regexp [string map {. \\.} [join [lrange [split $n :] 0 2] :]]:.*]
  foreach dd $d { puts "IPDEF $dd VLNV=[get_property VLNV $dd] LIC_REQ=[get_property -quiet REQUIRES_LICENSE $dd] LICKEYS=[get_property -quiet LICENSE_KEYS $dd] STATUS=[get_property -quiet LICENSE_STATUS $dd]" }
}
puts "=== IPDEF PROPS (pcie4)"
attempt { report_property [lindex [get_ipdefs -all -regexp xilinx.com:ip:pcie4_uscale_plus:.*] end] }
puts "=== PCIE4 IP"
attempt {
  create_ip -name pcie4_uscale_plus -vendor xilinx.com -library ip -module_name pcie_rp
  set ip [get_ips pcie_rp]
  puts "IPDEF [get_property IPDEF $ip]"
  foreach p {CONFIG.device_port_type CONFIG.PL_LINK_CAP_MAX_LINK_WIDTH CONFIG.PL_LINK_CAP_MAX_LINK_SPEED CONFIG.pcie_blk_locn CONFIG.select_quad CONFIG.gen_x0y0 CONFIG.axisten_if_width CONFIG.mode_selection} {
    attempt { puts "  $p = [get_property $p $ip]" }
    if {[catch {set_property $p ZZZ $ip} e]} { puts "  ALLOWED $p: [lindex [split $e \n] 0]" }
  }
  foreach dpt {Root_Port_of_PCI_Express_Root_Complex PCI_Express_Endpoint_device} {
    attempt { set_property CONFIG.device_port_type $dpt $ip; puts "  set device_port_type=$dpt OK" }
    foreach w {X1 X2 X4 X8 X16} {
      if {[catch {set_property CONFIG.PL_LINK_CAP_MAX_LINK_WIDTH $w $ip} e]} { puts "  $dpt width $w FAIL: [lindex [split $e \n] 0]" } else { puts "  $dpt width $w ok speed=[get_property CONFIG.PL_LINK_CAP_MAX_LINK_SPEED $ip] quad=[get_property -quiet CONFIG.select_quad $ip] locn=[get_property -quiet CONFIG.pcie_blk_locn $ip]" }
    }
    attempt { set_property CONFIG.PL_LINK_CAP_MAX_LINK_WIDTH X4 $ip; set_property CONFIG.PL_LINK_CAP_MAX_LINK_SPEED 8.0_GT/s $ip; validate_ip $ip; puts "  VALIDATE_OK $dpt x4 gen3 quad=[get_property -quiet CONFIG.select_quad $ip]" }
    if {[catch {set_property CONFIG.select_quad ZZZ $ip} e]} { puts "  ALLOWED select_quad ($dpt x4): [lindex [split $e \n] 0]" }
    attempt { set_property CONFIG.PL_LINK_CAP_MAX_LINK_WIDTH X8 $ip; if {[catch {set_property CONFIG.select_quad ZZZ $ip} e]} { puts "  ALLOWED select_quad ($dpt x8): [lindex [split $e \n] 0]" } }
    attempt { set_property CONFIG.PL_LINK_CAP_MAX_LINK_WIDTH X16 $ip; if {[catch {set_property CONFIG.select_quad ZZZ $ip} e]} { puts "  ALLOWED select_quad ($dpt x16): [lindex [split $e \n] 0]" } }
  }
}
puts "=== XDMA IP (AXI bridge root port)"
attempt {
  create_ip -name xdma -vendor xilinx.com -library ip -module_name xdma_rp
  set ip [get_ips xdma_rp]
  puts "IPDEF [get_property IPDEF $ip]"
  foreach p {CONFIG.functional_mode CONFIG.device_port_type CONFIG.pl_link_cap_max_link_width CONFIG.pl_link_cap_max_link_speed CONFIG.select_quad CONFIG.pcie_blk_locn} {
    attempt { puts "  $p = [get_property $p $ip]" }
    if {[catch {set_property $p ZZZ $ip} e]} { puts "  ALLOWED $p: [lindex [split $e \n] 0]" }
  }
  attempt { set_property CONFIG.functional_mode AXI_Bridge $ip; puts "  functional_mode=AXI_Bridge ok" }
  if {[catch {set_property CONFIG.device_port_type ZZZ $ip} e]} { puts "  ALLOWED device_port_type (bridge): [lindex [split $e \n] 0]" }
  attempt { set_property CONFIG.device_port_type Root_Port_of_PCI_Express_Root_Complex $ip; set_property CONFIG.pl_link_cap_max_link_width X4 $ip; set_property CONFIG.pl_link_cap_max_link_speed 8.0_GT/s $ip; validate_ip $ip; puts "  VALIDATE_OK xdma bridge RP x4 gen3 quad=[get_property -quiet CONFIG.select_quad $ip]" }
  attempt { set_property CONFIG.pl_link_cap_max_link_width X8 $ip; validate_ip $ip; puts "  VALIDATE_OK xdma bridge RP x8 gen3 quad=[get_property -quiet CONFIG.select_quad $ip]" }
  attempt { set_property CONFIG.functional_mode DMA $ip; if {[catch {set_property CONFIG.device_port_type ZZZ $ip} e]} { puts "  ALLOWED device_port_type (DMA): [lindex [split $e \n] 0]" } }
}
puts "=== GTY / CMAC / AURORA ipdefs present"
foreach n {cmac_usplus aurora_64b66b gtwizard_ultrascale xxv_ethernet l_ethernet} { puts "  $n: [get_ipdefs -quiet -all -regexp xilinx.com:ip:$n:.*]" }
puts "=== DONE"
