// SPDX-License-Identifier: GPL-3.0-or-later
// Verilog-2001 wrapper for Vivado IP Integrator block-design module reference.

`timescale 1ns / 1ps

module fwe_qsfp_100g_wrap (
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 clk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axil, ASSOCIATED_RESET aresetn" *)
    input  wire         clk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire         aresetn,
    input  wire         ddr4_calib_done,
    input  wire [511:0] mig_dbg,

    input  wire         qsfp_refclk_p,
    input  wire         qsfp_refclk_n,
    output wire         qsfp_gtrefclk00_out,
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 freerun_clk_out CLK" *)
    (* X_INTERFACE_PARAMETER = "FREQ_HZ 78125000" *)
    output wire         freerun_clk_out,

    input  wire         tx_usrclk2,
    input  wire         rx_usrclk2,
    output wire         gt_userclk_tx_reset_out,
    output wire         gt_userclk_rx_reset_out,
    output wire         gt_reset_all_out,
    input  wire         qpll0lock_in,
    input  wire         tx_reset_done_in,
    input  wire         rx_reset_done_in,
    input  wire         rx_cdr_stable_in,
    input  wire [3:0]   gtpowergood_in,
    input  wire [3:0]   rxcdrlock_in,
    input  wire [3:0]   txpmaresetdone_in,
    input  wire [3:0]   rxpmaresetdone_in,
    input  wire [3:0]   txprgdivresetdone_in,
    input  wire [3:0]   rxprgdivresetdone_in,
    output wire [11:0]  gt_loopback_out,
    output wire [3:0]   gt_txpolarity_out,
    output wire [3:0]   gt_rxpolarity_out,
    output wire [3:0]   gt_rxgearboxslip_out,
    output wire [27:0]  gt_txsequence_out,
    output wire [23:0]  gt_txheader_out,
    output wire [255:0] gt_userdata_tx_out,
    input  wire [255:0] gt_userdata_rx_in,
    input  wire [23:0]  gt_rxheader_in,
    input  wire [7:0]   gt_rxdatavalid_in,
    input  wire [7:0]   gt_rxheadervalid_in,

    output wire [31:0]  vio_probe_in0,
    output wire [31:0]  vio_probe_in1,
    output wire [31:0]  vio_probe_in2,
    output wire [31:0]  vio_probe_in3,
    output wire [31:0]  vio_probe_in4,
    output wire [31:0]  vio_probe_in5,
    output wire [31:0]  vio_probe_in6,
    output wire [31:0]  vio_probe_in7,
    output wire [31:0]  vio_probe_in8,
    output wire [31:0]  vio_probe_in9,
    input  wire [31:0]  vio_probe_out0,

    inout  wire         qsfp_scl_io,
    inout  wire         qsfp_sda_io,
    inout  wire         qsfp_mod_sel_l_io,
    inout  wire         qsfp_reset_l_io,
    inout  wire         qsfp_lp_mode_io,
    input  wire         qsfp_interrupt_l,
    input  wire         qsfp_mod_prsn_l,

    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil AWADDR" *)
    (* X_INTERFACE_PARAMETER = "PROTOCOL AXI4LITE, DATA_WIDTH 32, ADDR_WIDTH 12, NUM_READ_OUTSTANDING 1, NUM_WRITE_OUTSTANDING 1" *)
    input  wire [11:0]  s_axil_awaddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil AWVALID" *)
    input  wire         s_axil_awvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil AWREADY" *)
    output wire         s_axil_awready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil WDATA" *)
    input  wire [31:0]  s_axil_wdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil WSTRB" *)
    input  wire [3:0]   s_axil_wstrb,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil WVALID" *)
    input  wire         s_axil_wvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil WREADY" *)
    output wire         s_axil_wready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil BRESP" *)
    output wire [1:0]   s_axil_bresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil BVALID" *)
    output wire         s_axil_bvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil BREADY" *)
    input  wire         s_axil_bready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil ARADDR" *)
    input  wire [11:0]  s_axil_araddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil ARVALID" *)
    input  wire         s_axil_arvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil ARREADY" *)
    output wire         s_axil_arready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil RDATA" *)
    output wire [31:0]  s_axil_rdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil RRESP" *)
    output wire [1:0]   s_axil_rresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil RVALID" *)
    output wire         s_axil_rvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axil RREADY" *)
    input  wire         s_axil_rready
);

    fwe_qsfp_100g #(
        .SIM_FAST_I2C  (0),
        .SIM_BYPASS_GT (0)
    ) u_core (
        .clk                    (clk),
        .aresetn                (aresetn),
        .ddr4_calib_done        (ddr4_calib_done),
        .mig_dbg                (mig_dbg[39:0]),
        .qsfp_refclk_p          (qsfp_refclk_p),
        .qsfp_refclk_n          (qsfp_refclk_n),
        .qsfp_gtrefclk00_out    (qsfp_gtrefclk00_out),
        .freerun_clk_out        (freerun_clk_out),
        .tx_usrclk2             (tx_usrclk2),
        .rx_usrclk2             (rx_usrclk2),
        .gt_userclk_tx_reset_out(gt_userclk_tx_reset_out),
        .gt_userclk_rx_reset_out(gt_userclk_rx_reset_out),
        .gt_reset_all_out       (gt_reset_all_out),
        .qpll0lock_in           (qpll0lock_in),
        .tx_reset_done_in       (tx_reset_done_in),
        .rx_reset_done_in       (rx_reset_done_in),
        .rx_cdr_stable_in       (rx_cdr_stable_in),
        .gtpowergood_in         (gtpowergood_in),
        .rxcdrlock_in           (rxcdrlock_in),
        .txpmaresetdone_in      (txpmaresetdone_in),
        .rxpmaresetdone_in      (rxpmaresetdone_in),
        .txprgdivresetdone_in   (txprgdivresetdone_in),
        .rxprgdivresetdone_in   (rxprgdivresetdone_in),
        .gt_loopback_out        (gt_loopback_out),
        .gt_txpolarity_out      (gt_txpolarity_out),
        .gt_rxpolarity_out      (gt_rxpolarity_out),
        .gt_rxgearboxslip_out   (gt_rxgearboxslip_out),
        .gt_txsequence_out      (gt_txsequence_out),
        .gt_txheader_out        (gt_txheader_out),
        .gt_userdata_tx_out     (gt_userdata_tx_out),
        .gt_userdata_rx_in      (gt_userdata_rx_in),
        .gt_rxheader_in         (gt_rxheader_in),
        .gt_rxdatavalid_in      (gt_rxdatavalid_in),
        .gt_rxheadervalid_in    (gt_rxheadervalid_in),
        .vio_probe_in0          (vio_probe_in0),
        .vio_probe_in1          (vio_probe_in1),
        .vio_probe_in2          (vio_probe_in2),
        .vio_probe_in3          (vio_probe_in3),
        .vio_probe_in4          (vio_probe_in4),
        .vio_probe_in5          (vio_probe_in5),
        .vio_probe_in6          (vio_probe_in6),
        .vio_probe_in7          (vio_probe_in7),
        .vio_probe_in8          (vio_probe_in8),
        .vio_probe_in9          (vio_probe_in9),
        .vio_probe_out0         (vio_probe_out0),
        .qsfp_scl_io            (qsfp_scl_io),
        .qsfp_sda_io            (qsfp_sda_io),
        .qsfp_mod_sel_l_io      (qsfp_mod_sel_l_io),
        .qsfp_reset_l_io        (qsfp_reset_l_io),
        .qsfp_lp_mode_io        (qsfp_lp_mode_io),
        .qsfp_interrupt_l       (qsfp_interrupt_l),
        .qsfp_mod_prsn_l        (qsfp_mod_prsn_l),
        .s_axil_awaddr          (s_axil_awaddr),
        .s_axil_awvalid         (s_axil_awvalid),
        .s_axil_awready         (s_axil_awready),
        .s_axil_wdata           (s_axil_wdata),
        .s_axil_wstrb           (s_axil_wstrb),
        .s_axil_wvalid          (s_axil_wvalid),
        .s_axil_wready          (s_axil_wready),
        .s_axil_bresp           (s_axil_bresp),
        .s_axil_bvalid          (s_axil_bvalid),
        .s_axil_bready          (s_axil_bready),
        .s_axil_araddr          (s_axil_araddr),
        .s_axil_arvalid         (s_axil_arvalid),
        .s_axil_arready         (s_axil_arready),
        .s_axil_rdata           (s_axil_rdata),
        .s_axil_rresp           (s_axil_rresp),
        .s_axil_rvalid          (s_axil_rvalid),
        .s_axil_rready          (s_axil_rready)
    );

endmodule
