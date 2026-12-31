# SPDX-License-Identifier: GPL-3.0-or-later
# Silicon-verified QSFP28 GTY Quad 227 + 3.3V management constraints for XCKU5P_SINGLE_QSFP
# (xcku5p-ffvb676-2-i). Verified on live hardware via pull-up/pull-down input probing,
# SFF-8636 I2C alarm-mask IntL toggling, Page 03h hardware LP_MODE gating, and CMACE4_X0Y0 QPLL0 lock.
#
# High-speed SERDES:
#   - GTY Quad 227: GTYE4_CHANNEL_X0Y12..X0Y15 (Clock Region X3Y3, co-located with CMACE4_X0Y0)
#     RX0..3 P/N: D2/D1, C4/C3, B2/B1, A4/A3
#     TX0..3 P/N: F7/F6, E5/E4, D7/D6, B7/B6
#   - Reference clock: MGTREFCLK0_227 on K7 (P) / K6 (N) = 156.250000 MHz (measured 156.249712 MHz)
#
# Slow-speed 3.3V management (HD Banks 86 & 87, all with external PCB pull-ups to 3.3V except MOD_PRSN_L):
#   - QSFP_I2C_SCL     : A9  (Bank 86, LVCMOS33, external pull-up; drive open-drain)
#   - QSFP_I2C_SDA     : H9  (Bank 86, LVCMOS33, external pull-up; drive open-drain)
#   - QSFP_MOD_SEL_L   : J9  (Bank 86, LVCMOS33, external pull-up; active-low enable for module I2C)
#   - QSFP_RESET_L     : A10 (Bank 86, LVCMOS33, external pull-up; active-low module reset, keep 1/High-Z)
#   - QSFP_LP_MODE     : E11 (Bank 86, LVCMOS33, external pull-up; active-high Low-Power, drive 0 for High-Power)
#   - QSFP_INTERRUPT_L : C9  (Bank 86, LVCMOS33, external pull-up; active-low open-drain input from module)
#   - QSFP_MOD_PRSN_L  : C14 (Bank 87, LVCMOS33; pulled low to GND inside module when inserted)

set_property PACKAGE_PIN K7 [get_ports qsfp_refclk_p]
set_property PACKAGE_PIN K6 [get_ports qsfp_refclk_n]
create_clock -name qsfp_gt_refclk -period 6.400 [get_ports qsfp_refclk_p]

set_property -dict {PACKAGE_PIN A9  IOSTANDARD LVCMOS33 DRIVE 4 SLEW SLOW} [get_ports qsfp_scl_io]
set_property -dict {PACKAGE_PIN H9  IOSTANDARD LVCMOS33 DRIVE 4 SLEW SLOW} [get_ports qsfp_sda_io]
set_property -dict {PACKAGE_PIN J9  IOSTANDARD LVCMOS33 DRIVE 4 SLEW SLOW} [get_ports qsfp_mod_sel_l_io]
set_property -dict {PACKAGE_PIN A10 IOSTANDARD LVCMOS33 DRIVE 4 SLEW SLOW} [get_ports qsfp_reset_l_io]
set_property -dict {PACKAGE_PIN E11 IOSTANDARD LVCMOS33 DRIVE 4 SLEW SLOW} [get_ports qsfp_lp_mode_io]
set_property -dict {PACKAGE_PIN C9  IOSTANDARD LVCMOS33}                   [get_ports qsfp_interrupt_l]
set_property -dict {PACKAGE_PIN C14 IOSTANDARD LVCMOS33}                   [get_ports qsfp_mod_prsn_l]
