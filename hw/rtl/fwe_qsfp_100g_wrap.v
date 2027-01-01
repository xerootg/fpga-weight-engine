// SPDX-License-Identifier: GPL-3.0-or-later
// Verilog-2001 wrapper for Vivado IP Integrator block-design module reference.

`timescale 1ns / 1ps

module fwe_qsfp_100g_wrap (
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 clk CLK" *)
    (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME clk, ASSOCIATED_BUSIF s_axil:m_axi:m_axil, ASSOCIATED_RESET aresetn" *)
    input  wire         clk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "XIL_INTERFACENAME aresetn, POLARITY ACTIVE_LOW" *)
    input  wire         aresetn,
    input  wire         ddr4_calib_done,
    input  wire [511:0] mig_dbg,

    input  wire         qsfp_refclk_p,
    input  wire         qsfp_refclk_n,
    output wire         qsfp_gtrefclk00_out,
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
    input  wire         s_axil_rready,

    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi AWADDR" *)
    (* X_INTERFACE_PARAMETER = "PROTOCOL AXI4, DATA_WIDTH 256, ADDR_WIDTH 32, ID_WIDTH 0, MAX_BURST_LENGTH 128, NUM_READ_OUTSTANDING 4, NUM_WRITE_OUTSTANDING 4, SUPPORTS_NARROW_BURST 0, READ_WRITE_MODE READ_WRITE, HAS_LOCK 0, HAS_QOS 0, HAS_REGION 0" *)
    output wire [31:0]  m_axi_awaddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi AWLEN" *)
    output wire [7:0]   m_axi_awlen,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi AWSIZE" *)
    output wire [2:0]   m_axi_awsize,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi AWBURST" *)
    output wire [1:0]   m_axi_awburst,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi AWCACHE" *)
    output wire [3:0]   m_axi_awcache,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi AWPROT" *)
    output wire [2:0]   m_axi_awprot,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi AWVALID" *)
    output wire         m_axi_awvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi AWREADY" *)
    input  wire         m_axi_awready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi WDATA" *)
    output wire [255:0] m_axi_wdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi WSTRB" *)
    output wire [31:0]  m_axi_wstrb,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi WLAST" *)
    output wire         m_axi_wlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi WVALID" *)
    output wire         m_axi_wvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi WREADY" *)
    input  wire         m_axi_wready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi BRESP" *)
    input  wire [1:0]   m_axi_bresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi BVALID" *)
    input  wire         m_axi_bvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi BREADY" *)
    output wire         m_axi_bready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi ARADDR" *)
    output wire [31:0]  m_axi_araddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi ARLEN" *)
    output wire [7:0]   m_axi_arlen,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi ARSIZE" *)
    output wire [2:0]   m_axi_arsize,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi ARBURST" *)
    output wire [1:0]   m_axi_arburst,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi ARCACHE" *)
    output wire [3:0]   m_axi_arcache,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi ARPROT" *)
    output wire [2:0]   m_axi_arprot,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi ARVALID" *)
    output wire         m_axi_arvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi ARREADY" *)
    input  wire         m_axi_arready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi RDATA" *)
    input  wire [255:0] m_axi_rdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi RRESP" *)
    input  wire [1:0]   m_axi_rresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi RLAST" *)
    input  wire         m_axi_rlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi RVALID" *)
    input  wire         m_axi_rvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axi RREADY" *)
    output wire         m_axi_rready,

    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil AWADDR" *)
    (* X_INTERFACE_PARAMETER = "PROTOCOL AXI4LITE, DATA_WIDTH 32, ADDR_WIDTH 32, NUM_READ_OUTSTANDING 1, NUM_WRITE_OUTSTANDING 1" *)
    output wire [31:0]  m_axil_awaddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil AWPROT" *)
    output wire [2:0]   m_axil_awprot,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil AWVALID" *)
    output wire         m_axil_awvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil AWREADY" *)
    input  wire         m_axil_awready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil WDATA" *)
    output wire [31:0]  m_axil_wdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil WSTRB" *)
    output wire [3:0]   m_axil_wstrb,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil WVALID" *)
    output wire         m_axil_wvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil WREADY" *)
    input  wire         m_axil_wready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil BRESP" *)
    input  wire [1:0]   m_axil_bresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil BVALID" *)
    input  wire         m_axil_bvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil BREADY" *)
    output wire         m_axil_bready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil ARADDR" *)
    output wire [31:0]  m_axil_araddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil ARPROT" *)
    output wire [2:0]   m_axil_arprot,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil ARVALID" *)
    output wire         m_axil_arvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil ARREADY" *)
    input  wire         m_axil_arready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil RDATA" *)
    input  wire [31:0]  m_axil_rdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil RRESP" *)
    input  wire [1:0]   m_axil_rresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil RVALID" *)
    input  wire         m_axil_rvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 m_axil RREADY" *)
    output wire         m_axil_rready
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
        .s_axil_rready          (s_axil_rready),
        .m_axi_awaddr           (m_axi_awaddr),
        .m_axi_awlen            (m_axi_awlen),
        .m_axi_awsize           (m_axi_awsize),
        .m_axi_awburst          (m_axi_awburst),
        .m_axi_awcache          (m_axi_awcache),
        .m_axi_awprot           (m_axi_awprot),
        .m_axi_awvalid          (m_axi_awvalid),
        .m_axi_awready          (m_axi_awready),
        .m_axi_wdata            (m_axi_wdata),
        .m_axi_wstrb            (m_axi_wstrb),
        .m_axi_wlast            (m_axi_wlast),
        .m_axi_wvalid           (m_axi_wvalid),
        .m_axi_wready           (m_axi_wready),
        .m_axi_bresp            (m_axi_bresp),
        .m_axi_bvalid           (m_axi_bvalid),
        .m_axi_bready           (m_axi_bready),
        .m_axi_araddr           (m_axi_araddr),
        .m_axi_arlen            (m_axi_arlen),
        .m_axi_arsize           (m_axi_arsize),
        .m_axi_arburst          (m_axi_arburst),
        .m_axi_arcache          (m_axi_arcache),
        .m_axi_arprot           (m_axi_arprot),
        .m_axi_arvalid          (m_axi_arvalid),
        .m_axi_arready          (m_axi_arready),
        .m_axi_rdata            (m_axi_rdata),
        .m_axi_rresp            (m_axi_rresp),
        .m_axi_rlast            (m_axi_rlast),
        .m_axi_rvalid           (m_axi_rvalid),
        .m_axi_rready           (m_axi_rready),
        .m_axil_awaddr          (m_axil_awaddr),
        .m_axil_awprot          (m_axil_awprot),
        .m_axil_awvalid         (m_axil_awvalid),
        .m_axil_awready         (m_axil_awready),
        .m_axil_wdata           (m_axil_wdata),
        .m_axil_wstrb           (m_axil_wstrb),
        .m_axil_wvalid          (m_axil_wvalid),
        .m_axil_wready          (m_axil_wready),
        .m_axil_bresp           (m_axil_bresp),
        .m_axil_bvalid          (m_axil_bvalid),
        .m_axil_bready          (m_axil_bready),
        .m_axil_araddr          (m_axil_araddr),
        .m_axil_arprot          (m_axil_arprot),
        .m_axil_arvalid         (m_axil_arvalid),
        .m_axil_arready         (m_axil_arready),
        .m_axil_rdata           (m_axil_rdata),
        .m_axil_rresp           (m_axil_rresp),
        .m_axil_rvalid          (m_axil_rvalid),
        .m_axil_rready          (m_axil_rready)
    );

endmodule
