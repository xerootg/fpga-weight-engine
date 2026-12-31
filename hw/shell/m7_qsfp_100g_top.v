// SPDX-License-Identifier: GPL-3.0-or-later
// Top-level wrapper for M7 Unified Production Shell (XCKU5P_SINGLE_QSFP):
//   - XCKU5P_SINGLE_QSFP_dma_ddr4_wrapper (M6 2 MiB URAM BAR4 + 2 GiB DDR4-2666 + fwe_0 +
//     axi_quad_spi_0 + fwe_qsfp_0 mapped at BAR0 + 0x5000..0x5FFF)
//   - gtwiz_qsfp28_100g (Vivado BASIC-licensed gtwizard_ultrascale:1.7, Quad 227 X0Y12..X0Y15,
//     4 x 25.78125 Gbps = 103.125 Gbps Asynchronous 64B/66B Gearbox from 156.25 MHz K7/K6)
//   - vio_qsfp_0 (xilinx.com:ip:vio:3.0 on 78.125 MHz freerun_clk for Card #2 standalone JTAG)

`timescale 1ns / 1ps

module m7_qsfp_100g_top (
    // DDR4-2666 (2 GiB, MT40A512M16TB-062E) + 100 MHz system clock (H23/H24)
    output wire        c0_ddr4_act_n,
    output wire [16:0] c0_ddr4_adr,
    output wire [1:0]  c0_ddr4_ba,
    output wire [0:0]  c0_ddr4_bg,
    output wire [0:0]  c0_ddr4_ck_c,
    output wire [0:0]  c0_ddr4_ck_t,
    output wire [0:0]  c0_ddr4_cke,
    output wire [0:0]  c0_ddr4_cs_n,
    inout  wire [3:0]  c0_ddr4_dm_n,
    inout  wire [31:0] c0_ddr4_dq,
    inout  wire [3:0]  c0_ddr4_dqs_c,
    inout  wire [3:0]  c0_ddr4_dqs_t,
    output wire [0:0]  c0_ddr4_odt,
    output wire        c0_ddr4_reset_n,
    input  wire        c0_sys_clk_clk_n,
    input  wire        c0_sys_clk_clk_p,

    // PCIe Gen3 x8 (Quads 225 & 226)
    input  wire [7:0]  pcie_7x_mgt_rxn,
    input  wire [7:0]  pcie_7x_mgt_rxp,
    output wire [7:0]  pcie_7x_mgt_txn,
    output wire [7:0]  pcie_7x_mgt_txp,
    input  wire [0:0]  CLK_PCIe_100MHz_clk_n,
    input  wire [0:0]  CLK_PCIe_100MHz_clk_p,
    input  wire        PCI_PERSTN,

    // QSFP28 100G GTY Quad 227 (X0Y12..X0Y15) + 156.25 MHz MGTREFCLK0_227 (K7/K6)
    input  wire        qsfp_refclk_p,
    input  wire        qsfp_refclk_n,
    input  wire [3:0]  gt_rxp_in,
    input  wire [3:0]  gt_rxn_in,
    output wire [3:0]  gt_txp_out,
    output wire [3:0]  gt_txn_out,

    // QSFP28 3.3V SFF-8636 I2C & Control Pins (HD Banks 86 & 87)
    inout  wire        qsfp_scl_io,
    inout  wire        qsfp_sda_io,
    inout  wire        qsfp_mod_sel_l_io,
    inout  wire        qsfp_reset_l_io,
    inout  wire        qsfp_lp_mode_io,
    input  wire        qsfp_interrupt_l,
    input  wire        qsfp_mod_prsn_l
);

    wire         qsfp_gtrefclk00;
    wire         qsfp_freerun_clk;
    wire         gt_tx_usrclk2;
    wire         gt_rx_usrclk2;
    wire         gt_userclk_tx_rst;
    wire         gt_userclk_rx_rst;
    wire         gt_reset_all;
    wire         gt_qpll0lock;
    wire         gt_tx_reset_done;
    wire         gt_rx_reset_done;
    wire         gt_rx_cdr_stable;
    wire [3:0]   gt_powergood;
    wire [3:0]   gt_rxcdrlock;
    wire [3:0]   gt_txpmaresetdone;
    wire [3:0]   gt_rxpmaresetdone;
    wire [3:0]   gt_txprgdivresetdone;
    wire [3:0]   gt_rxprgdivresetdone;
    wire [11:0]  gt_loopback;
    wire [3:0]   gt_txpolarity;
    wire [3:0]   gt_rxpolarity;
    wire [3:0]   gt_rxgearboxslip;
    wire [27:0]  gt_txsequence;
    wire [23:0]  gt_txheader;
    wire [255:0] gt_userdata_tx;
    wire [255:0] gt_userdata_rx;
    wire [23:0]  gt_rxheader;
    wire [7:0]   gt_rxdatavalid;
    wire [7:0]   gt_rxheadervalid;

    wire [31:0]  vio_in0, vio_in1, vio_in2, vio_in3, vio_in4;
    wire [31:0]  vio_in5, vio_in6, vio_in7, vio_in8, vio_in9;
    wire [31:0]  vio_out0;

    XCKU5P_SINGLE_QSFP_dma_ddr4 u_bd (
        .CLK_PCIe_100MHz_clk_n   (CLK_PCIe_100MHz_clk_n),
        .CLK_PCIe_100MHz_clk_p   (CLK_PCIe_100MHz_clk_p),
        .PCI_PERSTN              (PCI_PERSTN),
        .c0_ddr4_act_n           (c0_ddr4_act_n),
        .c0_ddr4_adr             (c0_ddr4_adr),
        .c0_ddr4_ba              (c0_ddr4_ba),
        .c0_ddr4_bg              (c0_ddr4_bg),
        .c0_ddr4_ck_c            (c0_ddr4_ck_c),
        .c0_ddr4_ck_t            (c0_ddr4_ck_t),
        .c0_ddr4_cke             (c0_ddr4_cke),
        .c0_ddr4_cs_n            (c0_ddr4_cs_n),
        .c0_ddr4_dm_n            (c0_ddr4_dm_n),
        .c0_ddr4_dq              (c0_ddr4_dq),
        .c0_ddr4_dqs_c           (c0_ddr4_dqs_c),
        .c0_ddr4_dqs_t           (c0_ddr4_dqs_t),
        .c0_ddr4_odt             (c0_ddr4_odt),
        .c0_ddr4_reset_n         (c0_ddr4_reset_n),
        .c0_sys_clk_clk_n        (c0_sys_clk_clk_n),
        .c0_sys_clk_clk_p        (c0_sys_clk_clk_p),
        .pcie_7x_mgt_rxn         (pcie_7x_mgt_rxn),
        .pcie_7x_mgt_rxp         (pcie_7x_mgt_rxp),
        .pcie_7x_mgt_txn         (pcie_7x_mgt_txn),
        .pcie_7x_mgt_txp         (pcie_7x_mgt_txp),

        .qsfp_refclk_p           (qsfp_refclk_p),
        .qsfp_refclk_n           (qsfp_refclk_n),
        .qsfp_gtrefclk00_out     (qsfp_gtrefclk00),
        .freerun_clk_out         (qsfp_freerun_clk),

        .tx_usrclk2              (gt_tx_usrclk2),
        .rx_usrclk2              (gt_rx_usrclk2),
        .gt_userclk_tx_reset_out (gt_userclk_tx_rst),
        .gt_userclk_rx_reset_out (gt_userclk_rx_rst),
        .gt_reset_all_out        (gt_reset_all),
        .qpll0lock_in            (gt_qpll0lock),
        .tx_reset_done_in        (gt_tx_reset_done),
        .rx_reset_done_in        (gt_rx_reset_done),
        .rx_cdr_stable_in        (gt_rx_cdr_stable),
        .gtpowergood_in          (gt_powergood),
        .rxcdrlock_in            (gt_rxcdrlock),
        .txpmaresetdone_in       (gt_txpmaresetdone),
        .rxpmaresetdone_in       (gt_rxpmaresetdone),
        .txprgdivresetdone_in    (gt_txprgdivresetdone),
        .rxprgdivresetdone_in    (gt_rxprgdivresetdone),
        .gt_loopback_out         (gt_loopback),
        .gt_txpolarity_out       (gt_txpolarity),
        .gt_rxpolarity_out       (gt_rxpolarity),
        .gt_rxgearboxslip_out    (gt_rxgearboxslip),
        .gt_txsequence_out       (gt_txsequence),
        .gt_txheader_out         (gt_txheader),
        .gt_userdata_tx_out      (gt_userdata_tx),
        .gt_userdata_rx_in       (gt_userdata_rx),
        .gt_rxheader_in          (gt_rxheader),
        .gt_rxdatavalid_in       (gt_rxdatavalid),
        .gt_rxheadervalid_in     (gt_rxheadervalid),

        .vio_probe_in0           (vio_in0),
        .vio_probe_in1           (vio_in1),
        .vio_probe_in2           (vio_in2),
        .vio_probe_in3           (vio_in3),
        .vio_probe_in4           (vio_in4),
        .vio_probe_in5           (vio_in5),
        .vio_probe_in6           (vio_in6),
        .vio_probe_in7           (vio_in7),
        .vio_probe_in8           (vio_in8),
        .vio_probe_in9           (vio_in9),
        .vio_probe_out0          (vio_out0),

        .qsfp_scl_io             (qsfp_scl_io),
        .qsfp_sda_io             (qsfp_sda_io),
        .qsfp_mod_sel_l_io       (qsfp_mod_sel_l_io),
        .qsfp_reset_l_io         (qsfp_reset_l_io),
        .qsfp_lp_mode_io         (qsfp_lp_mode_io),
        .qsfp_interrupt_l        (qsfp_interrupt_l),
        .qsfp_mod_prsn_l         (qsfp_mod_prsn_l)
    );

    gtwiz_qsfp28_100g u_gtwiz (
        .gtwiz_userclk_tx_reset_in          (gt_userclk_tx_rst),
        .gtwiz_userclk_tx_srcclk_out        (),
        .gtwiz_userclk_tx_usrclk_out        (),
        .gtwiz_userclk_tx_usrclk2_out       (gt_tx_usrclk2),
        .gtwiz_userclk_tx_active_out        (),
        .gtwiz_userclk_rx_reset_in          (gt_userclk_rx_rst),
        .gtwiz_userclk_rx_srcclk_out        (),
        .gtwiz_userclk_rx_usrclk_out        (),
        .gtwiz_userclk_rx_usrclk2_out       (gt_rx_usrclk2),
        .gtwiz_userclk_rx_active_out        (),
        .gtwiz_reset_clk_freerun_in         (qsfp_freerun_clk),
        .gtwiz_reset_all_in                 (gt_reset_all),
        .gtwiz_reset_tx_pll_and_datapath_in (1'b0),
        .gtwiz_reset_tx_datapath_in         (1'b0),
        .gtwiz_reset_rx_pll_and_datapath_in (1'b0),
        .gtwiz_reset_rx_datapath_in         (1'b0),
        .gtwiz_reset_rx_cdr_stable_out      (gt_rx_cdr_stable),
        .gtwiz_reset_tx_done_out            (gt_tx_reset_done),
        .gtwiz_reset_rx_done_out            (gt_rx_reset_done),
        .gtwiz_userdata_tx_in               (gt_userdata_tx),
        .gtwiz_userdata_rx_out              (gt_userdata_rx),
        .gtrefclk00_in                      (qsfp_gtrefclk00),
        .qpll0lock_out                      (gt_qpll0lock),
        .qpll0outclk_out                    (),
        .qpll0outrefclk_out                 (),
        .gtyrxn_in                          (gt_rxn_in),
        .gtyrxp_in                          (gt_rxp_in),
        .loopback_in                        (gt_loopback),
        .rxgearboxslip_in                   (gt_rxgearboxslip),
        .rxpolarity_in                      (gt_rxpolarity),
        .rxprbscntreset_in                  (4'h0),
        .rxprbssel_in                       (16'h0000),
        .txheader_in                        (gt_txheader),
        .txpolarity_in                      (gt_txpolarity),
        .txprbssel_in                       (16'h0000),
        .txsequence_in                      (gt_txsequence),
        .gtpowergood_out                    (gt_powergood),
        .gtytxn_out                         (gt_txn_out),
        .gtytxp_out                         (gt_txp_out),
        .rxcdrlock_out                      (gt_rxcdrlock),
        .rxdatavalid_out                    (gt_rxdatavalid),
        .rxheader_out                       (gt_rxheader),
        .rxheadervalid_out                  (gt_rxheadervalid),
        .rxpmaresetdone_out                 (gt_rxpmaresetdone),
        .rxprbserr_out                      (),
        .rxprgdivresetdone_out              (gt_rxprgdivresetdone),
        .rxstartofseq_out                   (),
        .txpmaresetdone_out                 (gt_txpmaresetdone),
        .txprgdivresetdone_out              (gt_txprgdivresetdone)
    );

    vio_qsfp_0 u_vio (
        .clk        (qsfp_freerun_clk),
        .probe_in0  (vio_in0),
        .probe_in1  (vio_in1),
        .probe_in2  (vio_in2),
        .probe_in3  (vio_in3),
        .probe_in4  (vio_in4),
        .probe_in5  (vio_in5),
        .probe_in6  (vio_in6),
        .probe_in7  (vio_in7),
        .probe_in8  (vio_in8),
        .probe_in9  (vio_in9),
        .probe_out0 (vio_out0)
    );

endmodule
