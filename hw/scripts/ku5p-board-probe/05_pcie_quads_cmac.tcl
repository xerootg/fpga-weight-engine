create_project -in_memory -part xcku5p-ffvb676-2-e
create_ip -name xdma -vendor xilinx.com -library ip -module_name xdma_rp
set ip [get_ips xdma_rp]
set_property -dict [list CONFIG.functional_mode AXI_Bridge CONFIG.device_port_type Root_Port_of_PCI_Express_Root_Complex CONFIG.pl_link_cap_max_link_speed 8.0_GT/s] $ip
foreach w {X4 X8 X16} {
  set_property CONFIG.pl_link_cap_max_link_width $w $ip
  foreach q {GTY_Quad_224 GTY_Quad_225 GTY_Quad_226 GTY_Quad_227} {
    if {[catch {set_property CONFIG.select_quad $q $ip} e]} { puts "RP $w $q SET_FAIL: [string range [string map {\n { }} $e] 0 300]" } else {
      if {[catch {validate_ip $ip} e2]} { puts "RP $w $q set ok VALIDATE_FAIL: [string range [string map {\n { }} $e2] 0 200]" } else { puts "RP $w $q VALIDATE_OK (quad now [get_property CONFIG.select_quad $ip])" } }
  }
}
foreach w {X4 X8} { set_property CONFIG.pl_link_cap_max_link_width $w $ip; if {[catch {set_property CONFIG.select_quad ZZZ $ip} e]} { puts "ALLOWED $w: [string range [string map {\n { }} $e] 0 300]" } }
create_ip -name pcie4_uscale_plus -vendor xilinx.com -library ip -module_name p4
set p [get_ips p4]
set_property -dict [list CONFIG.device_port_type Root_Port_of_PCI_Express_Root_Complex CONFIG.PL_LINK_CAP_MAX_LINK_SPEED 8.0_GT/s CONFIG.PL_LINK_CAP_MAX_LINK_WIDTH X4] $p
foreach q {GTY_Quad_224 GTY_Quad_225 GTY_Quad_226 GTY_Quad_227} { if {[catch {set_property CONFIG.select_quad $q $p} e]} { puts "PCIE4 X4 $q SET_FAIL" } else { if {[catch {validate_ip $p} e2]} { puts "PCIE4 X4 $q VALIDATE_FAIL: [string range [string map {\n { }} $e2] 0 200]" } else { puts "PCIE4 X4 $q VALIDATE_OK" } } }
create_ip -name cmac_usplus -vendor xilinx.com -library ip -module_name cmac0
set c [get_ips cmac0]
puts "CMAC created: [get_property IPDEF $c]"
foreach pr {CONFIG.GT_GROUP_SELECT CONFIG.GT_REF_CLK_FREQ CONFIG.LANE1_GT_LOC CONFIG.INCLUDE_RS_FEC CONFIG.CMAC_CORE_SELECT} { catch { puts "  $pr = [get_property $pr $c]" } }
if {[catch {set_property CONFIG.GT_GROUP_SELECT ZZZ $c} e]} { puts "CMAC GT groups: [string range [string map {\n { }} $e] 0 400]" }
if {[catch {validate_ip $c} e]} { puts "CMAC VALIDATE_FAIL $e" } else { puts "CMAC VALIDATE_OK" }
if {[catch {generate_target instantiation_template [get_files -of_objects $c -filter {FILE_TYPE == IP}]} e]} { puts "CMAC GEN_TEMPLATE_FAIL: [string range [string map {\n { }} $e] 0 400]" } else { puts "CMAC GEN_TEMPLATE_OK" }
if {[catch {generate_target synthesis [get_files -of_objects $c -filter {FILE_TYPE == IP}]} e]} { puts "CMAC GEN_SYNTH_FAIL: [string range [string map {\n { }} $e] 0 600]" } else { puts "CMAC GEN_SYNTH_OK (licence check passed at generation)" }
puts "=== DONE"
