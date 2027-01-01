// SPDX-License-Identifier: GPL-3.0-or-later
// Unified 4-lane 100G QSFP28 link & management core for XCKU5P_SINGLE_QSFP (m7):
//   - Connects to project-level Vivado BASIC-licensed gtwiz_qsfp28_100g (gtwizard_ultrascale:1.7
//     on GTY Quad 227 X0Y12..X0Y15 @ 4 x 25.78125 Gbps = 103.125 Gbps, Asynchronous 64B/66B
//     Gearbox @ 390.625 MHz) and vio_qsfp_0 (xilinx.com:ip:vio:3.0).
//   - Self-contained freerun clock (78.125 MHz from IBUFDS_GTE4.ODIV2 -> BUFG_GT DIV=2) so
//     Card #2 runs standalone without a PCIe slot clock while Card #1 runs on PCIe + BAR0.
//   - Simple 10-line open-drain BAR0 + VIO GPIO bit-bang interface for QSFP28 3.3V pins
//     {SCL=A9, SDA=H9, MOD_SEL_L=J9, RESET_L=A10, LP_MODE=E11, INTERRUPT_L=C9, MOD_PRSN_L=C14}.
//   - IEEE 802.3 Clause 49 64B/66B sync-header block lock, automatic per-lane P/N polarity
//     correction, 4x4 physical-to-logical lane-ID crossbar, pipelined 32-word multi-lane elastic
//     deskew, pipelined per-lane IEEE CRC-32 framing, credit/NFC flow control, hardware PING/PONG
//     RTT & STREAM packet tester, and host BAR0 user packet TX/RX FIFOs.

`timescale 1ns / 1ps

module fwe_qsfp_100g #(
    parameter integer SIM_FAST_I2C    = 0,
    parameter integer SIM_BYPASS_GT   = 0,
    parameter integer SIM_BYPASS_ICAP = 0,
    parameter integer SIM_FAST_RETRY  = 0
) (
    input  wire         clk,              // 333.25 MHz ddr4_0/c0_ddr4_ui_clk
    input  wire         aresetn,          // rst_ddr4_0_333M/peripheral_aresetn
    input  wire         ddr4_calib_done,  // ddr4_0/c0_init_calib_complete
    input  wire [39:0]  mig_dbg,          // ddr4_0/dbg_bus[39:0]

    // QSFP28 156.25 MHz MGTREFCLK0_227 (K7/K6) -> exports gtrefclk00 & 78.125 MHz freerun_clk
    input  wire         qsfp_refclk_p,
    input  wire         qsfp_refclk_n,
    output wire         qsfp_gtrefclk00_out,
    output wire         freerun_clk_out,

    // Interface to gtwiz_qsfp28_100g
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

    // Interface to vio_qsfp_0 (freerun_clk domain)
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

    // QSFP28 3.3V management signals (HD Banks 86 & 87)
    inout  wire         qsfp_scl_io,
    inout  wire         qsfp_sda_io,
    inout  wire         qsfp_mod_sel_l_io,
    inout  wire         qsfp_reset_l_io,
    inout  wire         qsfp_lp_mode_io,
    input  wire         qsfp_interrupt_l,
    input  wire         qsfp_mod_prsn_l,

    // BAR0 + 0x5000 (4 KiB) AXI4-Lite slave (333.25 MHz clk domain)
    input  wire [11:0]  s_axil_awaddr,
    input  wire         s_axil_awvalid,
    output logic        s_axil_awready,
    input  wire [31:0]  s_axil_wdata,
    input  wire [3:0]   s_axil_wstrb,
    input  wire         s_axil_wvalid,
    output logic        s_axil_wready,
    output logic [1:0]  s_axil_bresp,
    output logic        s_axil_bvalid,
    input  wire         s_axil_bready,
    input  wire [11:0]  s_axil_araddr,
    input  wire         s_axil_arvalid,
    output logic        s_axil_arready,
    output logic [31:0] s_axil_rdata,
    output logic [1:0]  s_axil_rresp,
    output logic        s_axil_rvalid,
    input  wire         s_axil_rready,

    // 256-bit AXI4 Master (333.25 MHz clk domain -> DDR4 0x0..0x7FFF_FFFF & URAM Port B 0x8000_0000..0x801F_FFFF)
    output logic [31:0]  m_axi_awaddr,
    output logic [7:0]   m_axi_awlen,
    output wire  [2:0]   m_axi_awsize,
    output wire  [1:0]   m_axi_awburst,
    output wire  [3:0]   m_axi_awcache,
    output wire  [2:0]   m_axi_awprot,
    output logic         m_axi_awvalid,
    input  wire          m_axi_awready,
    output logic [255:0] m_axi_wdata,
    output wire  [31:0]  m_axi_wstrb,
    output logic         m_axi_wlast,
    output logic         m_axi_wvalid,
    input  wire          m_axi_wready,
    input  wire  [1:0]   m_axi_bresp,
    input  wire          m_axi_bvalid,
    output logic         m_axi_bready,
    output logic [31:0]  m_axi_araddr,
    output logic [7:0]   m_axi_arlen,
    output wire  [2:0]   m_axi_arsize,
    output wire  [1:0]   m_axi_arburst,
    output wire  [3:0]   m_axi_arcache,
    output wire  [2:0]   m_axi_arprot,
    output logic         m_axi_arvalid,
    input  wire          m_axi_arready,
    input  wire  [255:0] m_axi_rdata,
    input  wire  [1:0]   m_axi_rresp,
    input  wire          m_axi_rlast,
    input  wire          m_axi_rvalid,
    output logic         m_axi_rready,

    // 32-bit AXI4-Lite Master (333.25 MHz clk domain -> remote Card #2 fwe_0 CSRs at 0x6000..0x7FFF)
    output logic [31:0]  m_axil_awaddr,
    output wire  [2:0]   m_axil_awprot,
    output logic         m_axil_awvalid,
    input  wire          m_axil_awready,
    output logic [31:0]  m_axil_wdata,
    output wire  [3:0]   m_axil_wstrb,
    output logic         m_axil_wvalid,
    input  wire          m_axil_wready,
    input  wire  [1:0]   m_axil_bresp,
    input  wire          m_axil_bvalid,
    output logic         m_axil_bready,
    output logic [31:0]  m_axil_araddr,
    output wire  [2:0]   m_axil_arprot,
    output logic         m_axil_arvalid,
    input  wire          m_axil_arready,
    input  wire  [31:0]  m_axil_rdata,
    input  wire  [1:0]   m_axil_rresp,
    input  wire          m_axil_rvalid,
    output logic         m_axil_rready
);

    localparam logic [31:0] CORE_ID_MAGIC        = 32'h5153_4650; // "QSFP"
    localparam logic [31:0] REM_BRIDGE_CAP_MAGIC = 32'h5242_0001; // "RB\x00\x01"
    localparam logic [7:0]  BLK_IDLE      = 8'h1E;
    localparam logic [7:0]  BLK_AM        = 8'h4B;
    localparam logic [7:0]  BLK_SOP       = 8'h78;
    localparam logic [7:0]  BLK_EOP       = 8'h87;

    localparam logic [7:0]  PKT_PING            = 8'h01;
    localparam logic [7:0]  PKT_PONG            = 8'h02;
    localparam logic [7:0]  PKT_STREAM          = 8'h03;
    localparam logic [7:0]  PKT_USER            = 8'h10;
    localparam logic [7:0]  PKT_REM_AXI_WR_REQ  = 8'h20;
    localparam logic [7:0]  PKT_REM_AXI_WR_ACK  = 8'h21;
    localparam logic [7:0]  PKT_REM_AXI_RD_REQ  = 8'h22;
    localparam logic [7:0]  PKT_REM_AXI_RD_RESP = 8'h23;
    localparam logic [7:0]  PKT_REM_AXIL_REQ    = 8'h24;
    localparam logic [7:0]  PKT_REM_AXIL_RESP   = 8'h25;

    localparam logic [2:0]  REM_OP_NONE       = 3'd0;
    localparam logic [2:0]  REM_OP_AXI_WRITE  = 3'd1;
    localparam logic [2:0]  REM_OP_AXI_READ   = 3'd2;
    localparam logic [2:0]  REM_OP_AXIL_READ  = 3'd3;
    localparam logic [2:0]  REM_OP_AXIL_WRITE = 3'd4;
    localparam logic [2:0]  REM_OP_ABORT_CLR  = 3'd7;

    typedef struct packed {
        logic [6:0]  gpio_pins;     // {sda, scl, mod_sel_l, reset_l, lp_mode, int_l, prsn_l}
        logic [11:0] gt_stat;       // {rxcdrlock[3:0], gtpowergood[3:0], rx_cdr_stable, rx_reset_done, tx_reset_done, qpll0lock}
    } fr_stat_bundle_t;

    typedef struct packed {
        logic        rx_rdy;
        logic        ch_up;
        logic [3:0]  ln_up;
        logic [15:0] mig_stat;
    } local_telem_t;

    typedef struct packed {
        logic        rem_rx_rdy;
        logic        rem_ch_up;
        logic [3:0]  rem_ln_up;
        logic        ch_up;
        logic [3:0]  ln_up;
        logic [3:0]  blk_lock;
        logic [15:0] rem_mig;
        logic [3:0]  dsk_spread;
        logic [3:0]  auto_pol;
        logic [7:0]  phys_lids;
        logic [7:0]  hard_err;
        logic [7:0]  soft_err;
    } rx_stat_bundle_t;

    typedef struct packed {
        logic [31:0] link_status;
        logic [31:0] mig_and_map;
        logic [31:0] err_cnts;
        logic [31:0] gpio_in;
        logic [31:0] tx_pkt_cnt;
        logic [31:0] pong_cnt;
        logic [31:0] bench_cyc;
        logic [31:0] ui_cyc;
        logic [31:0] bench_stat;
        logic [31:0] rx_ok_cnt;
    } vio_telem_t;

    typedef struct packed {
        logic [31:0] bootsts;
        logic [15:0] rem_hi16;
        logic        fired;
        logic        armed;
        logic        bootsts_valid;
        logic        prerror;
        logic        prdone;
        logic        avail;
    } icap_stat_bundle_t;

    function automatic logic [31:0] icap_swap32(input logic [31:0] w);
        logic [31:0] r;
        for (int by = 0; by < 4; by++) begin
            for (int bi = 0; bi < 8; bi++) begin
                r[by*8 + bi] = w[by*8 + (7 - bi)];
            end
        end
        return r;
    endfunction

    function automatic logic [121:0] scramble64(
        input logic [63:0] raw_d,
        input logic [57:0] st_in
    );
        logic [63:0] scr;
        logic [57:0] st_out;
        logic        t39, t58;
        for (int i = 0; i < 64; i++) begin
            t39    = (i < 39) ? st_in[38 - i] : scr[i - 39];
            t58    = (i < 58) ? st_in[57 - i] : scr[i - 58];
            scr[i] = raw_d[i] ^ t39 ^ t58;
        end
        for (int k = 0; k < 58; k++) begin
            st_out[k] = scr[63 - k];
        end
        return {st_out, scr};
    endfunction

    function automatic logic [121:0] descramble64(
        input logic [63:0] scr_d,
        input logic [57:0] st_in
    );
        logic [63:0] raw_d;
        logic [57:0] st_out;
        logic        t39, t58;
        for (int i = 0; i < 64; i++) begin
            t39      = (i < 39) ? st_in[38 - i] : scr_d[i - 39];
            t58      = (i < 58) ? st_in[57 - i] : scr_d[i - 58];
            raw_d[i] = scr_d[i] ^ t39 ^ t58;
        end
        for (int k = 0; k < 58; k++) begin
            st_out[k] = scr_d[63 - k];
        end
        return {st_out, raw_d};
    endfunction

    function automatic logic [31:0] crc32_next64(
        input logic [31:0] crc_in,
        input logic [63:0] d
    );
        logic [31:0] c;
        logic        fb;
        c = crc_in;
        for (int b = 0; b < 64; b++) begin
            fb = c[0] ^ d[b];
            c  = {1'b0, c[31:1]} ^ (fb ? 32'hEDB8_8320 : 32'h0000_0000);
        end
        return c;
    endfunction

    function automatic logic [255:0] prbs_payload(
        input logic [31:0] pkt_seq,
        input logic [15:0] beat_idx
    );
        logic [63:0] s0, s1;
        s0 = ({pkt_seq, 16'h9E37, beat_idx} ^ 64'hA5A5_5A5A_3C3C_C3C3);
        s1 = {s0[30:0], s0[63:31]} + 64'h9E37_79B9_7F4A_7C15;
        return {
            s1 ^ 64'hF00D_CAFE_BEEF_1234,
            {s1[31:0], s1[63:32]} ^ 64'h1357_9BDF_2468_ACE0,
            ~s1 ^ 64'hC3C3_3C3C_5A5A_A5A5,
            s1
        };
    endfunction

    // -------------------------------------------------------------------------
    // 1. Quad 227 Reference Clock Buffer + Always-On 78.125 MHz Freerun Clock
    // -------------------------------------------------------------------------
    wire qsfp_refclk_odiv2;
    wire freerun_clk;
    assign freerun_clk_out = freerun_clk;

    generate
        if (SIM_BYPASS_GT == 0) begin : g_real_refclk
            IBUFDS_GTE4 #(
                .REFCLK_EN_TX_PATH  (1'b0),
                .REFCLK_HROW_CK_SEL (2'b00),
                .REFCLK_ICNTL_RX    (2'b00)
            ) u_qsfp_refclk_ibuf (
                .I     (qsfp_refclk_p),
                .IB    (qsfp_refclk_n),
                .CEB   (1'b0),
                .O     (qsfp_gtrefclk00_out),
                .ODIV2 (qsfp_refclk_odiv2)
            );

            BUFG_GT u_freerun_bufg (
                .I       (qsfp_refclk_odiv2),
                .CE      (1'b1),
                .CEMASK  (1'b0),
                .CLR     (1'b0),
                .CLRMASK (1'b0),
                .DIV     (3'b001),
                .O       (freerun_clk)
            );
        end else begin : g_sim_refclk
            assign qsfp_gtrefclk00_out = qsfp_refclk_p;
            assign qsfp_refclk_odiv2   = qsfp_refclk_p;
            assign freerun_clk         = qsfp_refclk_p;
        end
    endgenerate

    localparam int POR_BITS = (SIM_FAST_I2C != 0) ? 5 : 12;
    logic [POR_BITS-1:0] fr_por_cnt_q = '0;
    logic                fr_por_rst_q = 1'b1;
    always_ff @(posedge freerun_clk) begin
        if (&fr_por_cnt_q) begin
            fr_por_rst_q <= 1'b0;
        end else begin
            fr_por_cnt_q <= fr_por_cnt_q + 1'b1;
            fr_por_rst_q <= 1'b1;
        end
    end

    // -------------------------------------------------------------------------
    // 2. MIG Status Tap & Control CDCs
    // -------------------------------------------------------------------------
    logic [39:0] mig_dbg_ui_q = 40'd0;
    logic        calib_ui_q   = 1'b0;
    always_ff @(posedge clk) begin
        if (!aresetn) begin
            mig_dbg_ui_q <= 40'd0;
            calib_ui_q   <= 1'b0;
        end else begin
            mig_dbg_ui_q <= mig_dbg;
            calib_ui_q   <= ddr4_calib_done;
        end
    end
    wire        mig_tap_ok_ui     = (mig_dbg_ui_q[39:32] == 8'hA5) && mig_dbg_ui_q[0] && calib_ui_q;
    wire [15:0] local_mig_stat_ui = {mig_dbg_ui_q[39:32], 7'd0, mig_tap_ok_ui};

    // Default control: bit 0 = pull MOD_SEL_L low (0), bit 2 = pull LP_MODE low (0 -> High Power!),
    // bit 17 = freeze rx_auto_pol_q at 4'b0000 for standalone QSPI boot on XCKU5P_SINGLE_QSFP.
    // Bit 20 = pull SCL low, Bit 21 = pull SDA low (for direct software/VIO SFF-8636 bit-banging).
    logic [31:0] reg_ctrl_ui_q = 32'h0002_0005;
    wire  [31:0] ctrl_ui_to_fr;
    wire  [31:0] eff_ctrl_fr;
    wire  [31:0] eff_ctrl_ui;
    wire  [31:0] eff_ctrl_rx;

    xpm_cdc_array_single #(
        .DEST_SYNC_FF   (3),
        .INIT_SYNC_FF   (1),
        .SIM_ASSERT_CHK (0),
        .SRC_INPUT_REG  (0),
        .WIDTH          (32)
    ) u_cdc_ctrl_ui2fr (
        .src_clk  (clk),
        .src_in   (reg_ctrl_ui_q),
        .dest_clk (freerun_clk),
        .dest_out (ctrl_ui_to_fr)
    );

    assign eff_ctrl_fr = vio_probe_out0[31] ? vio_probe_out0 : ctrl_ui_to_fr;

    xpm_cdc_array_single #(
        .DEST_SYNC_FF   (3),
        .INIT_SYNC_FF   (1),
        .SIM_ASSERT_CHK (0),
        .SRC_INPUT_REG  (0),
        .WIDTH          (32)
    ) u_cdc_eff_fr2ui (
        .src_clk  (freerun_clk),
        .src_in   (eff_ctrl_fr),
        .dest_clk (clk),
        .dest_out (eff_ctrl_ui)
    );

    xpm_cdc_array_single #(
        .DEST_SYNC_FF   (3),
        .INIT_SYNC_FF   (1),
        .SIM_ASSERT_CHK (0),
        .SRC_INPUT_REG  (0),
        .WIDTH          (32)
    ) u_cdc_eff_fr2rx (
        .src_clk  (freerun_clk),
        .src_in   (eff_ctrl_fr),
        .dest_clk (rx_usrclk2),
        .dest_out (eff_ctrl_rx)
    );

    // -------------------------------------------------------------------------
    // 3. Direct Open-Drain QSFP28 3.3V Bit-Bang GPIO (BAR0 + VIO controllable)
    // -------------------------------------------------------------------------
    wire scl_in_raw, sda_in_raw, modsel_in_raw, reset_in_raw, lpmode_in_raw;
    logic pull_modsel_low_q = 1'b0;
    logic pull_reset_low_q  = 1'b0;
    logic pull_lpmode_low_q = 1'b0;
    logic pull_scl_low_q    = 1'b0;
    logic pull_sda_low_q    = 1'b0;

    always_ff @(posedge freerun_clk) begin
        if (fr_por_rst_q) begin
            pull_modsel_low_q <= 1'b0;
            pull_reset_low_q  <= 1'b0;
            pull_lpmode_low_q <= 1'b0;
            pull_scl_low_q    <= 1'b0;
            pull_sda_low_q    <= 1'b0;
        end else begin
            pull_modsel_low_q <= eff_ctrl_fr[0];
            pull_reset_low_q  <= eff_ctrl_fr[1];
            pull_lpmode_low_q <= eff_ctrl_fr[2];
            pull_scl_low_q    <= eff_ctrl_fr[20];
            pull_sda_low_q    <= eff_ctrl_fr[21];
        end
    end

    IOBUF u_iob_scl    (.I(1'b0), .O(scl_in_raw),    .T(~pull_scl_low_q),    .IO(qsfp_scl_io));
    IOBUF u_iob_sda    (.I(1'b0), .O(sda_in_raw),    .T(~pull_sda_low_q),    .IO(qsfp_sda_io));
    IOBUF u_iob_modsel (.I(1'b0), .O(modsel_in_raw), .T(~pull_modsel_low_q), .IO(qsfp_mod_sel_l_io));
    IOBUF u_iob_reset  (.I(1'b0), .O(reset_in_raw),  .T(~pull_reset_low_q),  .IO(qsfp_reset_l_io));
    IOBUF u_iob_lpmode (.I(1'b0), .O(lpmode_in_raw), .T(~pull_lpmode_low_q), .IO(qsfp_lp_mode_io));

    (* ASYNC_REG = "TRUE" *) logic [6:0] gpio_meta_fr_q = 7'h7F, gpio_sync_fr_q = 7'h7F;
    always_ff @(posedge freerun_clk) begin
        gpio_meta_fr_q <= {sda_in_raw, scl_in_raw, modsel_in_raw, reset_in_raw, lpmode_in_raw, qsfp_interrupt_l, qsfp_mod_prsn_l};
        gpio_sync_fr_q <= gpio_meta_fr_q;
    end

    wire [11:0] gt_stat_fr;
    xpm_cdc_array_single #(
        .DEST_SYNC_FF   (2),
        .INIT_SYNC_FF   (1),
        .SIM_ASSERT_CHK (0),
        .SRC_INPUT_REG  (0),
        .WIDTH          (12)
    ) u_cdc_gtstat_2fr (
        .src_clk  (1'b0),
        .src_in   ({rxcdrlock_in, gtpowergood_in, rx_cdr_stable_in, rx_reset_done_in, tx_reset_done_in, qpll0lock_in}),
        .dest_clk (freerun_clk),
        .dest_out (gt_stat_fr)
    );

    fr_stat_bundle_t fr_stat_fr, fr_stat_ui;
    assign fr_stat_fr = '{
        gpio_pins: gpio_sync_fr_q,
        gt_stat:   gt_stat_fr
    };

    xpm_cdc_array_single #(
        .DEST_SYNC_FF   (3),
        .INIT_SYNC_FF   (1),
        .SIM_ASSERT_CHK (0),
        .SRC_INPUT_REG  (0),
        .WIDTH          ($bits(fr_stat_bundle_t))
    ) u_cdc_frstat_fr2ui (
        .src_clk  (freerun_clk),
        .src_in   (fr_stat_fr),
        .dest_clk (clk),
        .dest_out (fr_stat_ui)
    );

    // -------------------------------------------------------------------------
    // 3B. ICAPE3 BOOTSTS Readback & Magic-Unlocked IPROG Hot-Reload (freerun_clk)
    //     Runs on 78.125 MHz crystal-derived freerun_clk so countdown + IPROG
    //     finish cleanly after Linux unmaps BAR0 and removes the PCIe function.
    // -------------------------------------------------------------------------
    localparam logic [31:0] ICAP_UNLOCK_MAGIC = 32'h4950_5247; // "IPRG"
    localparam logic [15:0] ICAP_GO_MAGIC     = 16'h474F;      // "GO"

    logic [31:0] reg_icap_wbstar_ui_q = 32'h0000_0000;
    logic        icap_unlocked_ui_q   = 1'b0;
    logic [31:0] icap_cmd_wbstar_ui_q = 32'h0000_0000;
    logic [15:0] icap_cmd_delay_ui_q  = 16'd350;
    logic [3:0]  icap_arm_hold_ui_q   = 4'd0;
    logic        icap_arm_tog_ui_q    = 1'b0;
    logic        icap_cancel_tog_ui_q = 1'b0;

    wire [47:0] icap_cmd_bus_fr;
    wire [31:0] icap_wbstar_cdc_fr = icap_cmd_bus_fr[47:16];
    wire [15:0] icap_delay_cdc_fr  = icap_cmd_bus_fr[15:0];
    wire        icap_arm_sync_fr;
    wire        icap_cancel_sync_fr;

    xpm_cdc_array_single #(
        .DEST_SYNC_FF   (2),
        .INIT_SYNC_FF   (1),
        .SIM_ASSERT_CHK (0),
        .SRC_INPUT_REG  (0),
        .WIDTH          (48)
    ) u_cdc_icap_cmd_ui2fr (
        .src_clk  (clk),
        .src_in   ({icap_cmd_wbstar_ui_q, icap_cmd_delay_ui_q}),
        .dest_clk (freerun_clk),
        .dest_out (icap_cmd_bus_fr)
    );

    xpm_cdc_single #(
        .DEST_SYNC_FF   (3),
        .INIT_SYNC_FF   (1),
        .SIM_ASSERT_CHK (0),
        .SRC_INPUT_REG  (0)
    ) u_cdc_icap_arm_ui2fr (
        .src_clk  (clk),
        .src_in   (icap_arm_tog_ui_q),
        .dest_clk (freerun_clk),
        .dest_out (icap_arm_sync_fr)
    );

    xpm_cdc_single #(
        .DEST_SYNC_FF   (3),
        .INIT_SYNC_FF   (1),
        .SIM_ASSERT_CHK (0),
        .SRC_INPUT_REG  (0)
    ) u_cdc_icap_cancel_ui2fr (
        .src_clk  (clk),
        .src_in   (icap_cancel_tog_ui_q),
        .dest_clk (freerun_clk),
        .dest_out (icap_cancel_sync_fr)
    );

    wire        icap_avail_raw;
    wire        icap_prdone_raw;
    wire        icap_prerror_raw;
    wire [31:0] icap_o_raw;
    logic       icap_csib_q  = 1'b1;
    logic       icap_rdwrb_q = 1'b1;
    logic [31:0] icap_din_q  = 32'hFFFF_FFFF;

    generate
        if (SIM_BYPASS_ICAP == 0) begin : g_icap
            ICAPE3 #(
                .DEVICE_ID         (32'h04A6_2093),
                .ICAP_AUTO_SWITCH  ("DISABLE"),
                .SIM_CFG_FILE_NAME ("NONE")
            ) u_icape3 (
                .AVAIL   (icap_avail_raw),
                .O       (icap_o_raw),
                .PRDONE  (icap_prdone_raw),
                .PRERROR (icap_prerror_raw),
                .CLK     (freerun_clk),
                .CSIB    (icap_csib_q),
                .I       (icap_din_q),
                .RDWRB   (icap_rdwrb_q)
            );
        end else begin : g_no_icap
            assign icap_avail_raw   = 1'b1;
            assign icap_prdone_raw  = 1'b0;
            assign icap_prerror_raw = 1'b0;
            assign icap_o_raw       = 32'h0000_0000;
        end
    endgenerate

    (* ASYNC_REG = "TRUE" *) logic [2:0] icap_flags_meta_fr_q = 3'b000, icap_flags_sync_fr_q = 3'b000;
    always_ff @(posedge freerun_clk) begin
        icap_flags_meta_fr_q <= {icap_prerror_raw, icap_prdone_raw, icap_avail_raw};
        icap_flags_sync_fr_q <= icap_flags_meta_fr_q;
    end
    wire icap_avail_fr   = icap_flags_sync_fr_q[0];
    wire icap_prdone_fr  = icap_flags_sync_fr_q[1];
    wire icap_prerror_fr = icap_flags_sync_fr_q[2];

    typedef enum logic [2:0] {
        ICAP_WAIT_AVAIL,
        ICAP_BOOT_RD,
        ICAP_IDLE,
        ICAP_COUNTDOWN,
        ICAP_STREAM_IPROG
    } icap_state_e;

    icap_state_e icap_st_fr_q         = ICAP_WAIT_AVAIL;
    logic [4:0]  icap_step_fr_q       = 5'd0;
    logic        icap_arm_prev_fr_q   = 1'b0;
    logic        icap_can_prev_fr_q   = 1'b0;
    logic        icap_arm_pend_fr_q   = 1'b0;
    logic [31:0] icap_wbstar_fr_q     = 32'h0000_0000;
    logic [15:0] icap_delay_fr_q      = 16'd350;
    logic [15:0] icap_rem_ticks_fr_q  = 16'd0;
    logic [16:0] icap_ms_sub_fr_q     = 17'd0;
    logic        icap_fast_cyc_fr_q   = 1'b0;
    logic [31:0] bootsts_fr_q         = 32'h0000_0000;
    logic        bootsts_valid_fr_q   = 1'b0;
    logic        icap_fired_fr_q      = 1'b0;

    wire icap_arm_pulse_fr    = !fr_por_rst_q && (icap_arm_sync_fr    != icap_arm_prev_fr_q);
    wire icap_cancel_pulse_fr = !fr_por_rst_q && (icap_cancel_sync_fr != icap_can_prev_fr_q);
    wire icap_armed_fr        = (icap_st_fr_q == ICAP_COUNTDOWN) || icap_arm_pend_fr_q;

    always_ff @(posedge freerun_clk) begin
        if (fr_por_rst_q) begin
            icap_st_fr_q        <= ICAP_WAIT_AVAIL;
            icap_step_fr_q      <= 5'd0;
            icap_csib_q         <= 1'b1;
            icap_rdwrb_q        <= 1'b1;
            icap_din_q          <= 32'hFFFF_FFFF;
            icap_arm_prev_fr_q  <= icap_arm_sync_fr;
            icap_can_prev_fr_q  <= icap_cancel_sync_fr;
            icap_arm_pend_fr_q  <= 1'b0;
            icap_rem_ticks_fr_q <= 16'd0;
            icap_ms_sub_fr_q    <= 17'd0;
            icap_fast_cyc_fr_q  <= 1'b0;
            bootsts_fr_q        <= 32'h0000_0000;
            bootsts_valid_fr_q  <= 1'b0;
            icap_fired_fr_q     <= 1'b0;
        end else begin
            icap_arm_prev_fr_q <= icap_arm_sync_fr;
            icap_can_prev_fr_q <= icap_cancel_sync_fr;

            if (icap_cancel_pulse_fr) begin
                icap_arm_pend_fr_q <= 1'b0;
            end else if (icap_arm_pulse_fr && icap_st_fr_q != ICAP_STREAM_IPROG) begin
                icap_wbstar_fr_q   <= icap_wbstar_cdc_fr;
                icap_delay_fr_q    <= icap_delay_cdc_fr;
                icap_arm_pend_fr_q <= 1'b1;
            end

            case (icap_st_fr_q)
                ICAP_WAIT_AVAIL: begin
                    icap_csib_q  <= 1'b1;
                    icap_rdwrb_q <= 1'b1;
                    icap_din_q   <= 32'hFFFF_FFFF;
                    if (icap_avail_fr) begin
                        icap_step_fr_q <= 5'd0;
                        icap_st_fr_q   <= ICAP_BOOT_RD;
                    end
                end

                ICAP_BOOT_RD: begin
                    icap_step_fr_q <= icap_step_fr_q + 5'd1;
                    case (icap_step_fr_q)
                        5'd0:  begin icap_csib_q <= 1'b1; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'hFFFF_FFFF); end
                        5'd1:  begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'hFFFF_FFFF); end
                        5'd2:  begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'hFFFF_FFFF); end
                        5'd3:  begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'hAA99_5566); end
                        5'd4:  begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'h2000_0000); end
                        5'd5:  begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'h2802_C001); end // Read 1 word BOOTSTS (5'b10110)
                        5'd6:  begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'h2000_0000); end
                        5'd7:  begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'h2000_0000); end
                        5'd8:  begin icap_csib_q <= 1'b1; icap_rdwrb_q <= 1'b0; icap_din_q <= 32'hFFFF_FFFF; end
                        5'd9:  begin icap_csib_q <= 1'b1; icap_rdwrb_q <= 1'b1; icap_din_q <= 32'hFFFF_FFFF; end
                        5'd10: begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b1; end
                        5'd11: begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b1; end
                        5'd12: begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b1; end
                        5'd13: begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b1; end
                        5'd14: begin
                            // 4th rising clock edge after CSIB=0 during readback (UG570 Fig 61 / SIM_CONFIGE3)
                            bootsts_fr_q <= icap_swap32(icap_o_raw);
                            icap_csib_q  <= 1'b1;
                            icap_rdwrb_q <= 1'b1;
                        end
                        5'd15: begin icap_csib_q <= 1'b1; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'hFFFF_FFFF); end
                        5'd16: begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'h2000_0000); end
                        5'd17: begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'h3000_8001); end
                        5'd18: begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'h0000_000D); end // DESYNC
                        5'd19: begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'h2000_0000); end
                        5'd20: begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'h2000_0000); end
                        default: begin
                            icap_csib_q        <= 1'b1;
                            icap_rdwrb_q       <= 1'b1;
                            icap_din_q         <= 32'hFFFF_FFFF;
                            bootsts_valid_fr_q <= 1'b1;
                            icap_step_fr_q     <= 5'd0;
                            icap_st_fr_q       <= ICAP_IDLE;
                        end
                    endcase
                end

                ICAP_IDLE: begin
                    icap_csib_q  <= 1'b1;
                    icap_rdwrb_q <= 1'b1;
                    icap_din_q   <= 32'hFFFF_FFFF;
                    if (!icap_cancel_pulse_fr && (icap_arm_pend_fr_q || icap_arm_pulse_fr)) begin
                        logic [15:0] d_arg;
                        d_arg               = icap_arm_pulse_fr ? icap_delay_cdc_fr : icap_delay_fr_q;
                        icap_wbstar_fr_q    <= icap_arm_pulse_fr ? icap_wbstar_cdc_fr : icap_wbstar_fr_q;
                        icap_arm_pend_fr_q  <= 1'b0;
                        icap_fast_cyc_fr_q  <= d_arg[15];
                        icap_ms_sub_fr_q    <= d_arg[15] ? 17'd0 : 17'd78124;
                        if (d_arg[15]) begin
                            icap_rem_ticks_fr_q <= {1'b0, (d_arg[14:0] == 15'd0) ? 15'd16 : d_arg[14:0]};
                        end else begin
                            icap_rem_ticks_fr_q <= {1'b0, (d_arg[14:0] == 15'd0) ? 15'd350 : d_arg[14:0]};
                        end
                        icap_st_fr_q <= ICAP_COUNTDOWN;
                    end
                end

                ICAP_COUNTDOWN: begin
                    icap_csib_q  <= 1'b1;
                    icap_rdwrb_q <= 1'b1;
                    icap_din_q   <= 32'hFFFF_FFFF;
                    if (icap_cancel_pulse_fr) begin
                        icap_rem_ticks_fr_q <= 16'd0;
                        icap_ms_sub_fr_q    <= 17'd0;
                        icap_st_fr_q        <= ICAP_IDLE;
                    end else if (icap_arm_pulse_fr) begin
                        icap_wbstar_fr_q   <= icap_wbstar_cdc_fr;
                        icap_arm_pend_fr_q <= 1'b0;
                        icap_fast_cyc_fr_q <= icap_delay_cdc_fr[15];
                        icap_ms_sub_fr_q   <= icap_delay_cdc_fr[15] ? 17'd0 : 17'd78124;
                        if (icap_delay_cdc_fr[15]) begin
                            icap_rem_ticks_fr_q <= {1'b0, (icap_delay_cdc_fr[14:0] == 15'd0) ? 15'd16 : icap_delay_cdc_fr[14:0]};
                        end else begin
                            icap_rem_ticks_fr_q <= {1'b0, (icap_delay_cdc_fr[14:0] == 15'd0) ? 15'd350 : icap_delay_cdc_fr[14:0]};
                        end
                    end else if (icap_rem_ticks_fr_q == 16'd0) begin
                        icap_step_fr_q <= 5'd0;
                        icap_st_fr_q   <= ICAP_STREAM_IPROG;
                    end else if (icap_fast_cyc_fr_q || icap_ms_sub_fr_q == 17'd0) begin
                        icap_rem_ticks_fr_q <= icap_rem_ticks_fr_q - 16'd1;
                        icap_ms_sub_fr_q    <= icap_fast_cyc_fr_q ? 17'd0 : 17'd78124;
                    end else begin
                        icap_ms_sub_fr_q <= icap_ms_sub_fr_q - 17'd1;
                    end
                end

                ICAP_STREAM_IPROG: begin
                    // UG570 Table 89: IPROG Using ICAP (byte-wise bit-swapped)
                    icap_step_fr_q <= icap_step_fr_q + 5'd1;
                    case (icap_step_fr_q)
                        5'd0:  begin icap_csib_q <= 1'b1; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'hFFFF_FFFF); end
                        5'd1:  begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'hFFFF_FFFF); end
                        5'd2:  begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'hFFFF_FFFF); end
                        5'd3:  begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'hAA99_5566); end
                        5'd4:  begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'h2000_0000); end
                        5'd5:  begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'h3002_0001); end // Write 1 word WBSTAR (5'b10000)
                        5'd6:  begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(icap_wbstar_fr_q); end
                        5'd7:  begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'h2000_0000); end
                        5'd8:  begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'h3000_8001); end // Write 1 word CMD (5'b00100)
                        5'd9:  begin icap_csib_q <= 1'b0; icap_rdwrb_q <= 1'b0; icap_din_q <= icap_swap32(32'h0000_000F); end // IPROG (0x0F)
                        5'd10, 5'd11, 5'd12, 5'd13, 5'd14, 5'd15: begin
                            icap_csib_q  <= 1'b0;
                            icap_rdwrb_q <= 1'b0;
                            icap_din_q   <= icap_swap32(32'h2000_0000);
                        end
                        default: begin
                            icap_csib_q     <= 1'b1;
                            icap_rdwrb_q    <= 1'b1;
                            icap_din_q      <= 32'hFFFF_FFFF;
                            icap_fired_fr_q <= 1'b1;
                            icap_step_fr_q  <= 5'd0;
                            icap_st_fr_q    <= ICAP_IDLE;
                        end
                    endcase
                end

                default: icap_st_fr_q <= ICAP_IDLE;
            endcase
        end
    end

    icap_stat_bundle_t icap_stat_fr, icap_stat_ui;
    assign icap_stat_fr = '{
        bootsts:       bootsts_fr_q,
        rem_hi16:      icap_rem_ticks_fr_q,
        fired:         icap_fired_fr_q,
        armed:         icap_armed_fr,
        bootsts_valid: bootsts_valid_fr_q,
        prerror:       icap_prerror_fr,
        prdone:        icap_prdone_fr,
        avail:         icap_avail_fr
    };

    xpm_cdc_array_single #(
        .DEST_SYNC_FF   (3),
        .INIT_SYNC_FF   (1),
        .SIM_ASSERT_CHK (0),
        .SRC_INPUT_REG  (0),
        .WIDTH          ($bits(icap_stat_bundle_t))
    ) u_cdc_icapstat_fr2ui (
        .src_clk  (freerun_clk),
        .src_in   (icap_stat_fr),
        .dest_clk (clk),
        .dest_out (icap_stat_ui)
    );

    // -------------------------------------------------------------------------
    // 4. Control Signals to gtwiz_qsfp28_100g
    // -------------------------------------------------------------------------
    logic [255:0] gt_tx_userdata_q  = 256'd0;
    logic [23:0]  gt_tx_header_q    = {4{6'b000010}};
    logic [3:0]   rx_gearbox_slip_q = 4'h0;

    wire [3:0] txpol_tx;
    xpm_cdc_array_single #(
        .DEST_SYNC_FF   (2),
        .INIT_SYNC_FF   (1),
        .SIM_ASSERT_CHK (0),
        .SRC_INPUT_REG  (0),
        .WIDTH          (4)
    ) u_cdc_txpol_fr2tx (
        .src_clk  (freerun_clk),
        .src_in   (eff_ctrl_fr[11:8]),
        .dest_clk (tx_usrclk2),
        .dest_out (txpol_tx)
    );

    wire tx_rst_done_tx;
    xpm_cdc_single #(
        .DEST_SYNC_FF   (3),
        .INIT_SYNC_FF   (1),
        .SIM_ASSERT_CHK (0),
        .SRC_INPUT_REG  (0)
    ) u_cdc_txrstdone_2tx (
        .src_clk  (1'b0),
        .src_in   (tx_reset_done_in),
        .dest_clk (tx_usrclk2),
        .dest_out (tx_rst_done_tx)
    );

    wire rx_rst_done_rx;
    xpm_cdc_single #(
        .DEST_SYNC_FF   (3),
        .INIT_SYNC_FF   (1),
        .SIM_ASSERT_CHK (0),
        .SRC_INPUT_REG  (0)
    ) u_cdc_rxrstdone_2rx (
        .src_clk  (1'b0),
        .src_in   (rx_reset_done_in),
        .dest_clk (rx_usrclk2),
        .dest_out (rx_rst_done_rx)
    );

    assign gt_userclk_tx_reset_out = ~((&txpmaresetdone_in) & (&txprgdivresetdone_in));
    assign gt_userclk_rx_reset_out = ~((&rxpmaresetdone_in) & (&rxprgdivresetdone_in));
    assign gt_reset_all_out        = fr_por_rst_q | eff_ctrl_fr[3];
    assign gt_loopback_out         = eff_ctrl_fr[4] ? 12'b010_010_010_010 :
                                     (eff_ctrl_fr[5] ? 12'b001_001_001_001 : 12'h000);
    assign gt_txpolarity_out       = txpol_tx;
    assign gt_rxpolarity_out       = 4'h0;
    assign gt_rxgearboxslip_out    = rx_gearbox_slip_q;
    assign gt_txsequence_out       = 28'd0;
    assign gt_txheader_out         = gt_tx_header_q;
    assign gt_userdata_tx_out      = gt_tx_userdata_q;

    // -------------------------------------------------------------------------
    // 5. Async TX/RX Packet FIFOs Between ui_clk (333.25 MHz) & GTY (390.625 MHz)
    // -------------------------------------------------------------------------
    logic         tx_afifo_wr_en;
    logic [259:0] tx_afifo_din;
    wire          tx_afifo_full;
    wire          tx_afifo_prog_full;
    wire          tx_afifo_empty;
    wire  [259:0] tx_afifo_dout;
    wire          tx_afifo_rd_en;
    wire          tx_afifo_wr_rst_busy;
    wire          tx_afifo_rd_rst_busy;

    wire fifo_rst_ui = ~aresetn | eff_ctrl_ui[3];

    xpm_fifo_async #(
        .CDC_SYNC_STAGES     (3),
        .DOUT_RESET_VALUE    ("0"),
        .ECC_MODE            ("no_ecc"),
        .FIFO_MEMORY_TYPE    ("block"),
        .FIFO_READ_LATENCY   (0),
        .FIFO_WRITE_DEPTH    (512),
        .FULL_RESET_VALUE    (0),
        .PROG_EMPTY_THRESH   (16),
        .PROG_FULL_THRESH    (224),
        .RD_DATA_COUNT_WIDTH (10),
        .READ_DATA_WIDTH     (260),
        .READ_MODE           ("fwft"),
        .RELATED_CLOCKS      (0),
        .SIM_ASSERT_CHK      (0),
        .USE_ADV_FEATURES    ("0707"),
        .WAKEUP_TIME         (0),
        .WRITE_DATA_WIDTH    (260),
        .WR_DATA_COUNT_WIDTH (10)
    ) u_tx_async_fifo (
        .rst           (fifo_rst_ui),
        .wr_clk        (clk),
        .wr_en         (tx_afifo_wr_en),
        .din           (tx_afifo_din),
        .full          (tx_afifo_full),
        .prog_full     (tx_afifo_prog_full),
        .wr_data_count (),
        .overflow      (),
        .wr_rst_busy   (tx_afifo_wr_rst_busy),
        .almost_full   (),
        .wr_ack        (),
        .rd_clk        (tx_usrclk2),
        .rd_en         (tx_afifo_rd_en),
        .dout          (tx_afifo_dout),
        .empty         (tx_afifo_empty),
        .prog_empty    (),
        .rd_data_count (),
        .underflow     (),
        .rd_rst_busy   (tx_afifo_rd_rst_busy),
        .almost_empty  (),
        .data_valid    (),
        .sleep         (1'b0),
        .injectsbiterr (1'b0),
        .injectdbiterr (1'b0),
        .sbiterr       (),
        .dbiterr       ()
    );

    logic         rx_afifo_wr_en;
    logic [259:0] rx_afifo_din;
    wire          rx_afifo_full;
    wire          rx_afifo_prog_full;
    wire          rx_afifo_empty;
    wire  [259:0] rx_afifo_dout;
    wire          rx_afifo_rd_en;
    wire          rx_afifo_wr_rst_busy;
    wire          rx_afifo_rd_rst_busy;

    logic rx_dom_rst_q = 1'b1;
    always_ff @(posedge rx_usrclk2) begin
        rx_dom_rst_q <= (~rx_rst_done_rx | eff_ctrl_rx[3]);
    end
    wire rx_dom_rst = rx_dom_rst_q;

    xpm_fifo_async #(
        .CDC_SYNC_STAGES     (3),
        .DOUT_RESET_VALUE    ("0"),
        .ECC_MODE            ("no_ecc"),
        .FIFO_MEMORY_TYPE    ("block"),
        .FIFO_READ_LATENCY   (0),
        .FIFO_WRITE_DEPTH    (512),
        .FULL_RESET_VALUE    (0),
        .PROG_EMPTY_THRESH   (16),
        .PROG_FULL_THRESH    (240),
        .RD_DATA_COUNT_WIDTH (10),
        .READ_DATA_WIDTH     (260),
        .READ_MODE           ("fwft"),
        .RELATED_CLOCKS      (0),
        .SIM_ASSERT_CHK      (0),
        .USE_ADV_FEATURES    ("0707"),
        .WAKEUP_TIME         (0),
        .WRITE_DATA_WIDTH    (260),
        .WR_DATA_COUNT_WIDTH (10)
    ) u_rx_async_fifo (
        .rst           (rx_dom_rst),
        .wr_clk        (rx_usrclk2),
        .wr_en         (rx_afifo_wr_en),
        .din           (rx_afifo_din),
        .full          (rx_afifo_full),
        .prog_full     (rx_afifo_prog_full),
        .wr_data_count (),
        .overflow      (),
        .wr_rst_busy   (rx_afifo_wr_rst_busy),
        .almost_full   (),
        .wr_ack        (),
        .rd_clk        (clk),
        .rd_en         (rx_afifo_rd_en),
        .dout          (rx_afifo_dout),
        .empty         (rx_afifo_empty),
        .prog_empty    (),
        .rd_data_count (),
        .underflow     (),
        .rd_rst_busy   (rx_afifo_rd_rst_busy),
        .almost_empty  (),
        .data_valid    (),
        .sleep         (1'b0),
        .injectsbiterr (1'b0),
        .injectdbiterr (1'b0),
        .sbiterr       (),
        .dbiterr       ()
    );

    // -------------------------------------------------------------------------
    // 6. TX 390.625 MHz 64B/66B AM/Idle Inserter & 4-Lane Clause 49 Scrambler
    // -------------------------------------------------------------------------
    rx_stat_bundle_t rx_stat_rx, rx_stat_ui;
    local_telem_t    local_telem_ui, local_telem_tx;

    assign local_telem_ui = '{
        rx_rdy:   ~rx_afifo_prog_full,
        ch_up:    rx_stat_ui.ch_up,
        ln_up:    rx_stat_ui.ln_up,
        mig_stat: local_mig_stat_ui
    };

    xpm_cdc_array_single #(
        .DEST_SYNC_FF   (3),
        .INIT_SYNC_FF   (1),
        .SIM_ASSERT_CHK (0),
        .SRC_INPUT_REG  (0),
        .WIDTH          ($bits(local_telem_t))
    ) u_cdc_telem_ui2tx (
        .src_clk  (clk),
        .src_in   (local_telem_ui),
        .dest_clk (tx_usrclk2),
        .dest_out (local_telem_tx)
    );

    localparam int AM_PERIOD_MASK = (SIM_FAST_I2C != 0) ? 10'h03F : 10'h3FF;
    logic [9:0]  tx_am_cnt_q = 10'd0;
    logic [7:0]  tx_am_seq_q = 8'd0;
    logic [57:0] tx_scr_st_q [0:3];

    wire tx_send_am       = ((tx_am_cnt_q & AM_PERIOD_MASK[9:0]) == AM_PERIOD_MASK[9:0]);
    wire tx_can_pop       = ~tx_send_am & ~tx_afifo_empty & ~tx_afifo_rd_rst_busy & tx_rst_done_tx;
    assign tx_afifo_rd_en = tx_can_pop;

    always_ff @(posedge tx_usrclk2) begin
        if (!tx_rst_done_tx) begin
            tx_am_cnt_q      <= 10'd0;
            tx_am_seq_q      <= 8'd0;
            gt_tx_userdata_q <= 256'd0;
            gt_tx_header_q   <= {4{6'b000010}};
            tx_scr_st_q[0]   <= 58'h155_5555_5555_5501;
            tx_scr_st_q[1]   <= 58'h2AA_AAAA_AAAA_AA02;
            tx_scr_st_q[2]   <= 58'h1C3_C3C3_C3C3_C304;
            tx_scr_st_q[3]   <= 58'h23C_3C3C_3C3C_3C08;
        end else begin
            logic [255:0] tx_ud_nxt;
            logic [23:0]  tx_hd_nxt;
            tx_am_cnt_q <= tx_am_cnt_q + 10'd1;
            if (tx_send_am) begin
                tx_am_seq_q <= tx_am_seq_q + 8'd1;
            end

            for (int ln = 0; ln < 4; ln++) begin
                logic [63:0]  raw_w;
                logic [1:0]   raw_h;
                logic [121:0] scr_res;
                logic [7:0]   lid_tag;
                lid_tag = {6'h2D, ln[1:0]};

                if (tx_send_am) begin
                    raw_h = 2'b10;
                    raw_w = {32'h64B6_6B00 ^ {24'd0, tx_am_seq_q}, ~lid_tag, lid_tag, 8'hA5, BLK_AM};
                end else if (tx_can_pop) begin
                    raw_h = tx_afifo_dout[259] ? 2'b10 : 2'b01;
                    raw_w = tx_afifo_dout[ln*64 +: 64];
                end else begin
                    raw_h = 2'b10;
                    raw_w = {{16'hD0A0, local_telem_tx.mig_stat},
                             {15'd0, local_telem_tx.rx_rdy},
                             {2'b00, local_telem_tx.ch_up, local_telem_tx.ln_up, 1'b1},
                             BLK_IDLE};
                end

                scr_res                 = scramble64(raw_w, tx_scr_st_q[ln]);
                tx_scr_st_q[ln]         <= scr_res[121:64];
                tx_ud_nxt[ln*64 +: 64]  = scr_res[63:0];
                tx_hd_nxt[ln*6 +: 6]    = {4'b0000, raw_h};
            end
            gt_tx_userdata_q <= tx_ud_nxt;
            gt_tx_header_q   <= tx_hd_nxt;
        end
    end

    // -------------------------------------------------------------------------
    // 7. RX 390.625 MHz 64B/66B Block Lock, Auto-Polarity, 4x4 Crossbar & Pipelined Deskew
    // -------------------------------------------------------------------------
    logic [3:0]  rx_block_lock_q = 4'h0;
    logic [3:0]  rx_lane_up_q    = 4'h0;
    logic        rx_channel_up_q = 1'b0;
    logic [5:0]  rx_sh_good_q   [0:3];
    logic [5:0]  rx_sh_win_q    [0:3];
    logic [4:0]  rx_sh_bad_q    [0:3];
    logic [5:0]  rx_slip_wait_q [0:3];
    logic [3:0]  rx_auto_pol_q  = 4'h0;
    logic [11:0] rx_pol_timer_q [0:3];
    logic [4:0]  rx_inv_hits_q  [0:3];
    logic [2:0]  rx_am_hits_q   [0:3];
    logic [1:0]  rx_phys_lid_q  [0:3];

    logic [63:0] r0_data_q [0:3];
    logic [1:0]  r0_hdr_q  [0:3];
    logic [3:0]  r0_val_q  = 4'h0;

    logic [57:0] rx_dscr_st_q [0:3];
    logic [63:0] r1_data_q [0:3];
    logic [1:0]  r1_hdr_q  [0:3];
    logic [3:0]  r1_val_q  = 4'h0;

    logic [7:0]  rx_soft_err_q = 8'd0;
    logic [7:0]  rx_hard_err_q = 8'd0;

    wire rx_clr_cnt = eff_ctrl_rx[6];
    localparam int POL_WIN_MASK = (SIM_FAST_I2C != 0) ? 12'h0FF : 12'h3FF;

    logic [3:0] rx_soft_err_inc;
    genvar gp;
    generate
        for (gp = 0; gp < 4; gp = gp + 1) begin : g_rx_lane
            always_ff @(posedge rx_usrclk2) begin
                if (rx_dom_rst) begin
                    rx_block_lock_q[gp]   <= 1'b0;
                    rx_lane_up_q[gp]      <= 1'b0;
                    rx_gearbox_slip_q[gp] <= 1'b0;
                    rx_auto_pol_q[gp]     <= 1'b0;
                    r0_val_q[gp]          <= 1'b0;
                    r1_val_q[gp]          <= 1'b0;
                    rx_soft_err_inc[gp]   <= 1'b0;
                    rx_sh_good_q[gp]      <= 6'd0;
                    rx_sh_win_q[gp]       <= 6'd0;
                    rx_sh_bad_q[gp]       <= 5'd0;
                    rx_slip_wait_q[gp]    <= 6'd0;
                    rx_pol_timer_q[gp]    <= 12'd0;
                    rx_inv_hits_q[gp]     <= 5'd0;
                    rx_am_hits_q[gp]      <= 3'd0;
                    rx_phys_lid_q[gp]     <= gp[1:0];
                    rx_dscr_st_q[gp]      <= 58'h155_5555_5555_5555;
                    r0_data_q[gp]         <= 64'd0;
                    r0_hdr_q[gp]          <= 2'b00;
                    r1_data_q[gp]         <= 64'd0;
                    r1_hdr_q[gp]          <= 2'b00;
                end else begin
                    logic         dv;
                    logic [1:0]   raw_h, pol_h;
                    logic [63:0]  raw_d, pol_d;
                    logic         eff_pol;
                    logic         hdr_ok;
                    logic [121:0] dscr_res;

                    dv      = gt_rxdatavalid_in[gp*2] & gt_rxheadervalid_in[gp*2];
                    raw_h   = gt_rxheader_in[gp*6 +: 2];
                    raw_d   = gt_userdata_rx_in[gp*64 +: 64];
                    eff_pol = rx_auto_pol_q[gp] ^ eff_ctrl_rx[12 + gp];
                    pol_h   = eff_pol ? ~raw_h : raw_h;
                    pol_d   = eff_pol ? ~raw_d : raw_d;
                    hdr_ok  = (pol_h == 2'b01) || (pol_h == 2'b10);

                    rx_gearbox_slip_q[gp] <= 1'b0;
                    rx_soft_err_inc[gp]   <= 1'b0;
                    if (rx_slip_wait_q[gp] != 6'd0) begin
                        rx_slip_wait_q[gp] <= rx_slip_wait_q[gp] - 6'd1;
                    end else if (dv) begin
                        if (!rx_block_lock_q[gp]) begin
                            if (hdr_ok) begin
                                if (rx_sh_good_q[gp] == 6'd63) begin
                                    rx_block_lock_q[gp] <= 1'b1;
                                    rx_sh_win_q[gp]     <= 6'd0;
                                    rx_sh_bad_q[gp]     <= 5'd0;
                                end else begin
                                    rx_sh_good_q[gp] <= rx_sh_good_q[gp] + 6'd1;
                                end
                            end else begin
                                rx_sh_good_q[gp]      <= 6'd0;
                                rx_gearbox_slip_q[gp] <= 1'b1;
                                rx_slip_wait_q[gp]    <= (SIM_BYPASS_GT != 0) ? 6'd2 : 6'd32;
                            end
                        end else begin
                            if (!hdr_ok) begin
                                rx_soft_err_inc[gp] <= 1'b1;
                                if (rx_sh_bad_q[gp] >= 5'd15) begin
                                    rx_block_lock_q[gp]   <= 1'b0;
                                    rx_lane_up_q[gp]      <= 1'b0;
                                    rx_am_hits_q[gp]      <= 3'd0;
                                    rx_sh_good_q[gp]      <= 6'd0;
                                    rx_gearbox_slip_q[gp] <= 1'b1;
                                    rx_slip_wait_q[gp]    <= (SIM_BYPASS_GT != 0) ? 6'd2 : 6'd32;
                                end else begin
                                    rx_sh_bad_q[gp] <= rx_sh_bad_q[gp] + 5'd1;
                                end
                            end
                            if (rx_sh_win_q[gp] == 6'd63) begin
                                rx_sh_win_q[gp] <= 6'd0;
                                rx_sh_bad_q[gp] <= 5'd0;
                            end else begin
                                rx_sh_win_q[gp] <= rx_sh_win_q[gp] + 6'd1;
                            end
                        end
                    end

                    r0_val_q[gp]  <= dv & rx_block_lock_q[gp];
                    r0_hdr_q[gp]  <= pol_h;
                    r0_data_q[gp] <= pol_d;

                    r1_val_q[gp] <= r0_val_q[gp];
                    if (r0_val_q[gp]) begin
                        dscr_res         = descramble64(r0_data_q[gp], rx_dscr_st_q[gp]);
                        rx_dscr_st_q[gp] <= dscr_res[121:64];
                        r1_data_q[gp]    <= dscr_res[63:0];
                        r1_hdr_q[gp]     <= r0_hdr_q[gp];

                        if (r0_hdr_q[gp] == 2'b10 && dscr_res[15:0] == {8'hA5, BLK_AM} &&
                            dscr_res[31:24] == ~dscr_res[23:16] && dscr_res[23:18] == 6'h2D) begin
                            rx_phys_lid_q[gp]  <= dscr_res[17:16];
                            rx_inv_hits_q[gp]  <= 5'd0;
                            rx_pol_timer_q[gp] <= 12'd0;
                            if (rx_am_hits_q[gp] == 3'd3) begin
                                rx_lane_up_q[gp] <= 1'b1;
                            end else begin
                                rx_am_hits_q[gp] <= rx_am_hits_q[gp] + 3'd1;
                            end
                        end else if (!rx_lane_up_q[gp] && !eff_ctrl_rx[17]) begin
                            if (r0_hdr_q[gp] == 2'b01 &&
                                ({dscr_res[63:48], dscr_res[7:0]} == ~{16'hD0A0, BLK_IDLE} ||
                                 dscr_res[15:0] == ~{8'hA5, BLK_AM})) begin
                                if (rx_inv_hits_q[gp] != 5'h1F) rx_inv_hits_q[gp] <= rx_inv_hits_q[gp] + 5'd1;
                            end
                            if ((rx_pol_timer_q[gp] & POL_WIN_MASK[11:0]) == POL_WIN_MASK[11:0]) begin
                                rx_pol_timer_q[gp] <= 12'd0;
                                if (rx_inv_hits_q[gp] >= 5'd8) begin
                                    rx_auto_pol_q[gp] <= ~rx_auto_pol_q[gp];
                                end
                                rx_inv_hits_q[gp] <= 5'd0;
                            end else begin
                                rx_pol_timer_q[gp] <= rx_pol_timer_q[gp] + 12'd1;
                            end
                        end
                    end
                    if (!rx_block_lock_q[gp]) begin
                        rx_lane_up_q[gp] <= 1'b0;
                        rx_am_hits_q[gp] <= 3'd0;
                    end
                end
            end
        end
    endgenerate

    always_ff @(posedge rx_usrclk2) begin
        if (rx_dom_rst || rx_clr_cnt) begin
            rx_soft_err_q <= 8'd0;
        end else if (|rx_soft_err_inc && rx_soft_err_q != 8'hFF) begin
            rx_soft_err_q <= rx_soft_err_q + 8'd1;
        end
    end

    logic [3:0]      perm_mask;
    logic [3:0][1:0] log_src_phys;
    always_comb begin
        perm_mask = 4'h0;
        for (int k = 0; k < 4; k++) log_src_phys[k] = k[1:0];
        for (int p = 0; p < 4; p++) begin
            perm_mask[rx_phys_lid_q[p]]    = rx_lane_up_q[p];
            log_src_phys[rx_phys_lid_q[p]] = p[1:0];
        end
    end
    wire all_lanes_perm_ok = (&rx_lane_up_q) && (perm_mask == 4'hF);

    // Stage R1B/R2: register physical-to-logical lane map + 4x4 crossbar + AM/IDLE pre-decode
    // using packed vectors and explicit 4:1 case muxes (avoids xsim nested unpacked-array indexing
    // and ensures every input into the 32x68 RAM32M16 LUTRAMs comes directly from FF Q pins).
    logic [3:0][1:0] log_src_phys_q      = {2'd3, 2'd2, 2'd1, 2'd0};
    logic            all_lanes_perm_ok_q = 1'b0;

    wire [3:0] r1_is_am_phys = {
        (r1_hdr_q[3] == 2'b10) && (r1_data_q[3][15:0] == {8'hA5, BLK_AM}),
        (r1_hdr_q[2] == 2'b10) && (r1_data_q[2][15:0] == {8'hA5, BLK_AM}),
        (r1_hdr_q[1] == 2'b10) && (r1_data_q[1][15:0] == {8'hA5, BLK_AM}),
        (r1_hdr_q[0] == 2'b10) && (r1_data_q[0][15:0] == {8'hA5, BLK_AM})
    };
    wire [3:0] r1_is_idle_phys = {
        (r1_hdr_q[3] == 2'b10) && (r1_data_q[3][7:0] == BLK_IDLE),
        (r1_hdr_q[2] == 2'b10) && (r1_data_q[2][7:0] == BLK_IDLE),
        (r1_hdr_q[1] == 2'b10) && (r1_data_q[1][7:0] == BLK_IDLE),
        (r1_hdr_q[0] == 2'b10) && (r1_data_q[0][7:0] == BLK_IDLE)
    };

    logic [3:0]  r2_val_q     = 4'h0;
    logic [3:0]  r2_is_am_q   = 4'h0;
    logic [3:0]  r2_is_idle_q = 4'h0;
    logic [1:0]  r2_hdr_q     [0:3];
    logic [63:0] r2_data_q    [0:3];

    initial begin
        for (int k = 0; k < 4; k++) begin
            r2_hdr_q[k]  = 2'b00;
            r2_data_q[k] = 64'd0;
        end
    end

    always_ff @(posedge rx_usrclk2) begin
        if (rx_dom_rst) begin
            all_lanes_perm_ok_q <= 1'b0;
            log_src_phys_q      <= {2'd3, 2'd2, 2'd1, 2'd0};
        end else begin
            all_lanes_perm_ok_q <= all_lanes_perm_ok;
            log_src_phys_q      <= log_src_phys;
        end
    end

    logic [4:0]  dsk_wr_ptr_q  [0:3];
    logic [4:0]  dsk_rd_ptr_q  [0:3];
    logic [4:0]  dsk_am_ptr_q  [0:3];
    logic [7:0]  dsk_am_seq_q  [0:3];
    logic [3:0]  dsk_am_seen_q  = 4'h0;
    logic [3:0]  dsk_spread_q   = 4'd0;

    // Per-lane 1D reset-free 32x68 distributed LUTRAM (infers 5x RAM32M16 per lane = 20 LUTRAMs total;
    // bits [67:66] carry pre-decoded {is_idle, is_am} for 1-LUT Stage B consumption).
    logic [67:0] dsk_pipe_q [0:3];
    logic        dsk_pipe_val_q = 1'b0;

    generate
        for (genvar gk = 0; gk < 4; gk++) begin : g_dsk_ram
            logic        mux_val, mux_am, mux_idle;
            logic [1:0]  mux_hdr;
            logic [63:0] mux_data;
            always_comb begin
                case (log_src_phys_q[gk])
                    2'd0: begin
                        mux_val  = r1_val_q[0];
                        mux_am   = r1_is_am_phys[0];
                        mux_idle = r1_is_idle_phys[0];
                        mux_hdr  = r1_hdr_q[0];
                        mux_data = r1_data_q[0];
                    end
                    2'd1: begin
                        mux_val  = r1_val_q[1];
                        mux_am   = r1_is_am_phys[1];
                        mux_idle = r1_is_idle_phys[1];
                        mux_hdr  = r1_hdr_q[1];
                        mux_data = r1_data_q[1];
                    end
                    2'd2: begin
                        mux_val  = r1_val_q[2];
                        mux_am   = r1_is_am_phys[2];
                        mux_idle = r1_is_idle_phys[2];
                        mux_hdr  = r1_hdr_q[2];
                        mux_data = r1_data_q[2];
                    end
                    default: begin
                        mux_val  = r1_val_q[3];
                        mux_am   = r1_is_am_phys[3];
                        mux_idle = r1_is_idle_phys[3];
                        mux_hdr  = r1_hdr_q[3];
                        mux_data = r1_data_q[3];
                    end
                endcase
            end

            always_ff @(posedge rx_usrclk2) begin
                if (rx_dom_rst || !all_lanes_perm_ok_q) begin
                    r2_val_q[gk] <= 1'b0;
                end else begin
                    r2_val_q[gk] <= mux_val;
                end
                r2_is_am_q[gk]   <= mux_am;
                r2_is_idle_q[gk] <= mux_idle;
                r2_hdr_q[gk]     <= mux_hdr;
                r2_data_q[gk]    <= mux_data;
            end

            (* ram_style = "distributed" *) logic [67:0] dsk_lutram [0:31];
            logic [67:0] rdata_q = 68'd0;
            initial begin
                for (int idx = 0; idx < 32; idx++) dsk_lutram[idx] = 68'd0;
            end
            always_ff @(posedge rx_usrclk2) begin
                if (r2_val_q[gk]) begin
                    dsk_lutram[dsk_wr_ptr_q[gk]] <= {r2_is_idle_q[gk], r2_is_am_q[gk], r2_hdr_q[gk], r2_data_q[gk]};
                end
                rdata_q <= dsk_lutram[dsk_rd_ptr_q[gk]];
            end
            assign dsk_pipe_q[gk] = rdata_q;
        end
    endgenerate

    logic        rem_rx_rdy_rx_q = 1'b1;
    logic        rem_ch_up_rx_q  = 1'b0;
    logic [3:0]  rem_ln_up_rx_q  = 4'h0;
    logic [15:0] rem_mig_rx_q    = 16'd0;

    wire am_seqs_match = (&dsk_am_seen_q) &&
                         (dsk_am_seq_q[0] == dsk_am_seq_q[1]) &&
                         (dsk_am_seq_q[0] == dsk_am_seq_q[2]) &&
                         (dsk_am_seq_q[0] == dsk_am_seq_q[3]);

    logic [4:0] am_occ [0:3];
    logic [4:0] rd_occ [0:3];
    logic       am_cushion_ok;
    logic       rd_all_avail;
    logic [4:0] min_occ, max_occ;
    always_comb begin
        am_cushion_ok = 1'b1;
        rd_all_avail  = 1'b1;
        min_occ       = 5'd31;
        max_occ       = 5'd0;
        for (int k = 0; k < 4; k++) begin
            am_occ[k] = (dsk_wr_ptr_q[k] - dsk_am_ptr_q[k]) & 5'h1F;
            rd_occ[k] = (dsk_wr_ptr_q[k] - dsk_rd_ptr_q[k]) & 5'h1F;
            if (am_occ[k] < 5'd4 || am_occ[k] > 5'd19) am_cushion_ok = 1'b0;
            if (rd_occ[k] == 5'd0) rd_all_avail = 1'b0;
            if (am_occ[k] < min_occ) min_occ = am_occ[k];
            if (am_occ[k] > max_occ) max_occ = am_occ[k];
        end
    end

    // Registered deskew alignment & error-drop pipeline stages (keeps 390.625 MHz / 2.56 ns <= 3 LUT levels)
    logic       am_err_drop_q    = 1'b0;
    logic       am_align_rdy_q   = 1'b0;
    logic [3:0] am_spread_cand_q = 4'd0;

    always_ff @(posedge rx_usrclk2) begin
        if (rx_dom_rst || !all_lanes_perm_ok_q) begin
            rx_channel_up_q  <= 1'b0;
            am_err_drop_q    <= 1'b0;
            am_align_rdy_q   <= 1'b0;
            am_spread_cand_q <= 4'd0;
            dsk_am_seen_q    <= 4'h0;
            dsk_pipe_val_q   <= 1'b0;
            rx_afifo_wr_en   <= 1'b0;
            rx_afifo_din     <= 260'd0;
            if (rx_dom_rst) begin
                rx_hard_err_q   <= 8'd0;
                rem_rx_rdy_rx_q <= 1'b1;
                rem_ch_up_rx_q  <= 1'b0;
                rem_ln_up_rx_q  <= 4'h0;
                rem_mig_rx_q    <= 16'd0;
            end
            for (int k = 0; k < 4; k++) begin
                dsk_wr_ptr_q[k] <= 5'd0;
                dsk_rd_ptr_q[k] <= 5'd0;
                dsk_am_ptr_q[k] <= 5'd0;
                dsk_am_seq_q[k] <= 8'd0;
            end
        end else begin
            logic [3:0] am_seen_nxt;
            logic       new_am_written;
            logic [4:0] sp_diff_comb;
            if (rx_clr_cnt) rx_hard_err_q <= 8'd0;
            rx_afifo_wr_en <= 1'b0;
            am_err_drop_q  <= 1'b0;
            new_am_written = 1'b0;
            sp_diff_comb   = max_occ - min_occ;

            // Stage B: consume registered dsk_lutram output (isolated from Stage A pointer mux)
            if (dsk_pipe_val_q && rx_channel_up_q) begin
                logic any_am, all_am_ok;
                any_am    = dsk_pipe_q[0][66] | dsk_pipe_q[1][66] | dsk_pipe_q[2][66] | dsk_pipe_q[3][66];
                all_am_ok = dsk_pipe_q[0][66] && dsk_pipe_q[1][66] &&
                            dsk_pipe_q[2][66] && dsk_pipe_q[3][66] &&
                            (dsk_pipe_q[0][39:32] == dsk_pipe_q[1][39:32]) &&
                            (dsk_pipe_q[0][39:32] == dsk_pipe_q[2][39:32]) &&
                            (dsk_pipe_q[0][39:32] == dsk_pipe_q[3][39:32]);

                if (any_am && !all_am_ok) begin
                    am_err_drop_q   <= 1'b1;
                    rx_channel_up_q <= 1'b0;
                    if (rx_hard_err_q != 8'hFF && !rx_clr_cnt) rx_hard_err_q <= rx_hard_err_q + 8'd1;
                end else if (!any_am) begin
                    if (dsk_pipe_q[0][67]) begin
                        rem_rx_rdy_rx_q <= dsk_pipe_q[0][16];
                        rem_ch_up_rx_q  <= dsk_pipe_q[0][13];
                        rem_ln_up_rx_q  <= dsk_pipe_q[0][12:9];
                        if (dsk_pipe_q[0][63:48] == 16'hD0A0) begin
                            rem_mig_rx_q <= dsk_pipe_q[0][47:32];
                        end
                    end else if (!rx_afifo_full && !rx_afifo_wr_rst_busy) begin
                        rx_afifo_wr_en <= 1'b1;
                        rx_afifo_din   <= {
                            (dsk_pipe_q[0][65:64] == 2'b10),
                            3'b000,
                            dsk_pipe_q[3][63:0],
                            dsk_pipe_q[2][63:0],
                            dsk_pipe_q[1][63:0],
                            dsk_pipe_q[0][63:0]
                        };
                    end
                end
            end

            // Advance per-lane deskew write pointers (actual RAM write is in g_dsk_ram)
            am_seen_nxt = am_err_drop_q ? 4'h0 : dsk_am_seen_q;
            for (int k = 0; k < 4; k++) begin
                if (r2_val_q[k]) begin
                    if (r2_is_am_q[k]) begin
                        dsk_am_ptr_q[k] <= dsk_wr_ptr_q[k];
                        dsk_am_seq_q[k] <= r2_data_q[k][39:32];
                        am_seen_nxt[k]  = 1'b1;
                        new_am_written  = 1'b1;
                    end
                    dsk_wr_ptr_q[k] <= dsk_wr_ptr_q[k] + 5'd1;
                end
            end
            dsk_am_seen_q <= am_seen_nxt;

            // Pipeline alignment comparator into a single register so Stage A pointer load is 1 LUT level
            am_align_rdy_q   <= !rx_channel_up_q && !am_err_drop_q && !new_am_written && am_seqs_match && am_cushion_ok;
            am_spread_cand_q <= sp_diff_comb[3:0];

            // Stage A: align pointers or advance dsk_lutram read pointers (rdata_q latches in g_dsk_ram)
            if (!rx_channel_up_q) begin
                dsk_pipe_val_q <= 1'b0;
                if (!am_err_drop_q && !new_am_written && am_align_rdy_q) begin
                    for (int k = 0; k < 4; k++) begin
                        dsk_rd_ptr_q[k] <= dsk_am_ptr_q[k];
                    end
                    dsk_spread_q    <= am_spread_cand_q;
                    rx_channel_up_q <= 1'b1;
                    am_align_rdy_q  <= 1'b0;
                end
            end else begin
                if (rd_all_avail) begin
                    for (int k = 0; k < 4; k++) begin
                        dsk_rd_ptr_q[k] <= dsk_rd_ptr_q[k] + 5'd1;
                    end
                    dsk_pipe_val_q <= 1'b1;
                end else begin
                    dsk_pipe_val_q <= 1'b0;
                end
            end
        end
    end

    assign rx_stat_rx = '{
        rem_rx_rdy: rem_rx_rdy_rx_q,
        rem_ch_up:  rem_ch_up_rx_q,
        rem_ln_up:  rem_ln_up_rx_q,
        ch_up:      rx_channel_up_q,
        ln_up:      rx_lane_up_q,
        blk_lock:   rx_block_lock_q,
        rem_mig:    rem_mig_rx_q,
        dsk_spread: dsk_spread_q,
        auto_pol:   rx_auto_pol_q,
        phys_lids:  {rx_phys_lid_q[3], rx_phys_lid_q[2], rx_phys_lid_q[1], rx_phys_lid_q[0]},
        hard_err:   rx_hard_err_q,
        soft_err:   rx_soft_err_q
    };

    xpm_cdc_array_single #(
        .DEST_SYNC_FF   (3),
        .INIT_SYNC_FF   (1),
        .SIM_ASSERT_CHK (0),
        .SRC_INPUT_REG  (0),
        .WIDTH          ($bits(rx_stat_bundle_t))
    ) u_cdc_rxstat_rx2ui (
        .src_clk  (rx_usrclk2),
        .src_in   (rx_stat_rx),
        .dest_clk (clk),
        .dest_out (rx_stat_ui)
    );

    // -------------------------------------------------------------------------
    // 8. Packet Engine in ui_clk (333.25 MHz): PING/PONG Echo, STREAM, USER FIFOs
    // -------------------------------------------------------------------------
    logic         echo_wr_en;
    logic [259:0] echo_din;
    wire          echo_full;
    wire          echo_prog_full;
    wire          echo_empty;
    wire  [259:0] echo_dout;
    logic         echo_rd_en;

    xpm_fifo_sync #(
        .DOUT_RESET_VALUE    ("0"),
        .ECC_MODE            ("no_ecc"),
        .FIFO_MEMORY_TYPE    ("block"),
        .FIFO_READ_LATENCY   (0),
        .FIFO_WRITE_DEPTH    (512),
        .FULL_RESET_VALUE    (0),
        .PROG_EMPTY_THRESH   (16),
        .PROG_FULL_THRESH    (240),
        .RD_DATA_COUNT_WIDTH (10),
        .READ_DATA_WIDTH     (260),
        .READ_MODE           ("fwft"),
        .SIM_ASSERT_CHK      (0),
        .USE_ADV_FEATURES    ("0707"),
        .WAKEUP_TIME         (0),
        .WRITE_DATA_WIDTH    (260),
        .WR_DATA_COUNT_WIDTH (10)
    ) u_echo_fifo (
        .rst           (fifo_rst_ui),
        .wr_clk        (clk),
        .wr_en         (echo_wr_en),
        .din           (echo_din),
        .full          (echo_full),
        .prog_full     (echo_prog_full),
        .wr_data_count (),
        .overflow      (),
        .wr_rst_busy   (),
        .almost_full   (),
        .wr_ack        (),
        .rd_en         (echo_rd_en),
        .dout          (echo_dout),
        .empty         (echo_empty),
        .prog_empty    (),
        .rd_data_count (),
        .underflow     (),
        .rd_rst_busy   (),
        .almost_empty  (),
        .data_valid    (),
        .sleep         (1'b0),
        .injectsbiterr (1'b0),
        .injectdbiterr (1'b0),
        .sbiterr       (),
        .dbiterr       ()
    );

    logic         utx_wr_en;
    logic [259:0] utx_din;
    wire          utx_full;
    wire          utx_empty;
    wire  [259:0] utx_dout;
    logic         utx_rd_en;
    wire  [9:0]   utx_cnt;

    xpm_fifo_sync #(
        .DOUT_RESET_VALUE    ("0"),
        .ECC_MODE            ("no_ecc"),
        .FIFO_MEMORY_TYPE    ("block"),
        .FIFO_READ_LATENCY   (0),
        .FIFO_WRITE_DEPTH    (512),
        .FULL_RESET_VALUE    (0),
        .PROG_EMPTY_THRESH   (16),
        .PROG_FULL_THRESH    (480),
        .RD_DATA_COUNT_WIDTH (10),
        .READ_DATA_WIDTH     (260),
        .READ_MODE           ("fwft"),
        .SIM_ASSERT_CHK      (0),
        .USE_ADV_FEATURES    ("0707"),
        .WAKEUP_TIME         (0),
        .WRITE_DATA_WIDTH    (260),
        .WR_DATA_COUNT_WIDTH (10)
    ) u_user_tx_fifo (
        .rst           (fifo_rst_ui),
        .wr_clk        (clk),
        .wr_en         (utx_wr_en),
        .din           (utx_din),
        .full          (utx_full),
        .prog_full     (),
        .wr_data_count (),
        .overflow      (),
        .wr_rst_busy   (),
        .almost_full   (),
        .wr_ack        (),
        .rd_en         (utx_rd_en),
        .dout          (utx_dout),
        .empty         (utx_empty),
        .prog_empty    (),
        .rd_data_count (utx_cnt),
        .underflow     (),
        .rd_rst_busy   (),
        .almost_empty  (),
        .data_valid    (),
        .sleep         (1'b0),
        .injectsbiterr (1'b0),
        .injectdbiterr (1'b0),
        .sbiterr       (),
        .dbiterr       ()
    );

    logic         urx_wr_en;
    logic [259:0] urx_din;
    wire          urx_full;
    wire          urx_empty;
    wire  [259:0] urx_dout;
    logic         urx_rd_en;
    wire  [9:0]   urx_cnt;

    xpm_fifo_sync #(
        .DOUT_RESET_VALUE    ("0"),
        .ECC_MODE            ("no_ecc"),
        .FIFO_MEMORY_TYPE    ("block"),
        .FIFO_READ_LATENCY   (0),
        .FIFO_WRITE_DEPTH    (512),
        .FULL_RESET_VALUE    (0),
        .PROG_EMPTY_THRESH   (16),
        .PROG_FULL_THRESH    (480),
        .RD_DATA_COUNT_WIDTH (10),
        .READ_DATA_WIDTH     (260),
        .READ_MODE           ("fwft"),
        .SIM_ASSERT_CHK      (0),
        .USE_ADV_FEATURES    ("0707"),
        .WAKEUP_TIME         (0),
        .WRITE_DATA_WIDTH    (260),
        .WR_DATA_COUNT_WIDTH (10)
    ) u_user_rx_fifo (
        .rst           (fifo_rst_ui),
        .wr_clk        (clk),
        .wr_en         (urx_wr_en),
        .din           (urx_din),
        .full          (urx_full),
        .prog_full     (),
        .wr_data_count (),
        .overflow      (),
        .wr_rst_busy   (),
        .almost_full   (),
        .wr_ack        (),
        .rd_en         (urx_rd_en),
        .dout          (urx_dout),
        .empty         (urx_empty),
        .prog_empty    (),
        .rd_data_count (urx_cnt),
        .underflow     (),
        .rd_rst_busy   (),
        .almost_empty  (),
        .data_valid    (),
        .sleep         (1'b0),
        .injectsbiterr (1'b0),
        .injectdbiterr (1'b0),
        .sbiterr       (),
        .dbiterr       ()
    );

    logic [31:0] ui_cyc_q = 32'd0;
    always_ff @(posedge clk) begin
        if (!aresetn) ui_cyc_q <= 32'd0;
        else          ui_cyc_q <= ui_cyc_q + 32'd1;
    end

    logic vio_btrig_d_q = 1'b0;
    always_ff @(posedge clk) vio_btrig_d_q <= eff_ctrl_ui[30];
    wire vio_bench_pulse = eff_ctrl_ui[31] && eff_ctrl_ui[30] && !vio_btrig_d_q;

    logic [15:0] bench_beats_q       = 16'd16;
    logic [7:0]  bench_mode_q        = PKT_PING;
    logic [31:0] bench_total_pkts_q  = 32'd16384;
    logic        axil_bench_start_q  = 1'b0;
    logic        axil_utx_send_q     = 1'b0;
    logic [15:0] axil_utx_beats_q    = 16'd1;
    logic [31:0] axil_utx_arg0_q     = 32'd0;

    logic        bench_busy_q        = 1'b0;
    logic        bench_done_q        = 1'b0;
    logic [15:0] run_bench_beats_q   = 16'd16;
    logic [7:0]  run_bench_mode_q    = PKT_PING;
    logic [31:0] run_bench_total_q   = 32'd16384;
    logic [31:0] bench_sent_q        = 32'd0;
    logic [31:0] bench_pong_rcvd_q   = 32'd0;
    logic [31:0] bench_start_cyc_q   = 32'd0;
    logic [31:0] bench_elapsed_cyc_q = 32'd0;
    logic [15:0] last_rtt_cyc_q      = 16'd0;

    logic [31:0] tx_pkt_cnt_q        = 32'd0;
    logic [31:0] rx_pkt_ok_cnt_q     = 32'd0;
    logic [31:0] pong_rx_cnt_q       = 32'd0;
    logic [15:0] crc_err_cnt_q       = 16'd0;
    logic [13:0] payload_err_cnt_q   = 14'd0;

    wire ui_clr_cnt = eff_ctrl_ui[6];

    // -------------------------------------------------------------------------
    // 8B. M9 100G Remote Worker Bridge: Initiator + Responder + AXI4/AXIL Masters
    // -------------------------------------------------------------------------
    localparam int REM_RETRY_CYCLES = (SIM_FAST_RETRY != 0) ? 256 : 2666; // ~8.0 us on 333.25 MHz hardware
    localparam int REM_MAX_RETRIES  = 64;

    // Power-of-two window check on registered 33-bit end_addr = {1'b0, base} + {1'b0, byte_len}
    // (evaluated in INIT_VALIDATE after INIT_IDLE registers end_addr and 1..16 MiB byte_len bounds).
    function automatic logic valid_registered_window(
        input logic [31:0] base,
        input logic [32:0] end_addr
    );
        logic in_ddr4, in_uram;
        in_ddr4 = (base[31] == 1'b0) &&
                  ((end_addr[32:31] == 2'b00) || (end_addr == 33'h0_8000_0000));
        in_uram = (base[31:21] == 11'h400) &&
                  ((end_addr[32:21] == 12'h400) || (end_addr == 33'h0_8020_0000));
        return in_ddr4 || in_uram;
    endfunction

    function automatic logic valid_axi_chunk(
        input logic [31:0] addr,
        input logic [15:0] beats
    );
        logic [8:0] page_end_beats;
        page_end_beats = {2'b00, addr[11:5]} + beats[8:0];
        return (addr[4:0] == 5'd0) && (beats >= 16'd1) && (beats <= 16'd128) &&
               (page_end_beats <= 9'd128) &&
               ((addr[31] == 1'b0) || (addr[31:21] == 11'h400));
    endfunction

    function automatic logic [7:0] calc_chunk_beats(
        input logic [31:0] loc_addr,
        input logic [31:0] rem_addr,
        input logic [19:0] beats_left
    );
        logic [7:0] max_loc, max_rem, lim;
        max_loc = 8'd128 - {1'b0, loc_addr[11:5]};
        max_rem = 8'd128 - {1'b0, rem_addr[11:5]};
        lim     = (max_loc < max_rem) ? max_loc : max_rem;
        if (beats_left < {12'd0, lim}) return beats_left[7:0];
        else                           return lim;
    endfunction

    typedef enum logic [2:0] {
        TXP_IDLE,
        TXP_ECHO_STREAM,
        TXP_SOP,
        TXP_DATA,
        TXP_EOP
    } txp_state_e;

    typedef enum logic [2:0] {
        TXSRC_PRBS,
        TXSRC_USER,
        TXSRC_RESP_META,
        TXSRC_RESP_BUF,
        TXSRC_INIT_META,
        TXSRC_INIT_BUF
    } txp_src_e;

    typedef enum logic [3:0] {
        INIT_IDLE,
        INIT_VALIDATE,
        INIT_PREP_CHUNK,
        INIT_LOC_RD_AR,
        INIT_LOC_RD_R,
        INIT_REQ_TX,
        INIT_WAIT_TX,
        INIT_WAIT_RESP,
        INIT_LOC_WR_AW,
        INIT_LOC_WR_W,
        INIT_LOC_WR_B
    } init_state_e;

    typedef enum logic [3:0] {
        RESP_IDLE,
        RESP_AXI_WR_AW,
        RESP_AXI_WR_W,
        RESP_AXI_WR_B,
        RESP_AXI_RD_AR,
        RESP_AXI_RD_R,
        RESP_AXIL_WR,
        RESP_AXIL_RD,
        RESP_REQ_TX,
        RESP_WAIT_TX
    } resp_state_e;

    typedef enum logic [1:0] {
        RXP_WAIT_SOP,
        RXP_DATA,
        RXP_CHECK_EOP,
        RXP_EMIT_ECHO_EOP
    } rxp_state_e;

    // Reset-free 128x256 (4 KiB = 1x RAMB36E2 each) store-and-forward chunk BRAMs
    (* ram_style = "block" *) logic [255:0] init_buf [0:127];
    (* ram_style = "block" *) logic [255:0] resp_buf [0:127];
    logic         init_buf_we;
    logic [6:0]   init_buf_waddr;
    logic [255:0] init_buf_wdata;
    logic         init_buf_re;
    logic [6:0]   init_buf_raddr;
    logic [255:0] init_buf_rdata_q = 256'd0;

    logic         resp_buf_we;
    logic [6:0]   resp_buf_waddr;
    logic [255:0] resp_buf_wdata;
    logic         resp_buf_re;
    logic [6:0]   resp_buf_raddr;
    logic [255:0] resp_buf_rdata_q = 256'd0;

    initial begin
        for (int bi = 0; bi < 128; bi++) begin
            init_buf[bi] = 256'd0;
            resp_buf[bi] = 256'd0;
        end
    end

    always_ff @(posedge clk) begin
        if (init_buf_we) init_buf[init_buf_waddr] <= init_buf_wdata;
        if (init_buf_re) init_buf_rdata_q         <= init_buf[init_buf_raddr];
    end

    always_ff @(posedge clk) begin
        if (resp_buf_we) resp_buf[resp_buf_waddr] <= resp_buf_wdata;
        if (resp_buf_re) resp_buf_rdata_q         <= resp_buf[resp_buf_raddr];
    end

    // Host BAR0 + 0x505C..0x507C Remote Bridge CSR registers
    logic [31:0] reg_rem_loc_addr_q   = 32'd0;
    logic [31:0] reg_rem_rem_addr_q   = 32'd0;
    logic [31:0] reg_rem_byte_len_q   = 32'd0;
    logic [31:0] reg_rem_axil_wdata_q = 32'd0;
    logic [31:0] reg_rem_axil_rdata_q = 32'd0;
    logic        axil_rem_start_q     = 1'b0;
    logic [2:0]  axil_rem_op_q        = REM_OP_NONE;
    logic        axil_rem_abort_q     = 1'b0;

    init_state_e init_st_q            = INIT_IDLE;
    logic [2:0]  init_op_q            = REM_OP_NONE;
    logic [31:0] init_cur_loc_q       = 32'd0;
    logic [31:0] init_cur_rem_q       = 32'd0;
    logic [32:0] init_loc_end_q       = 33'd0;
    logic [32:0] init_rem_end_q       = 33'd0;
    logic        init_len_align_ok_q  = 1'b0;
    logic [19:0] init_beats_left_q    = 20'd0;
    logic [7:0]  init_chunk_beats_q   = 8'd1;
    logic [7:0]  init_idx_q           = 8'd0;
    logic [31:0] init_axil_wdata_q    = 32'd0;
    logic [31:0] init_req_id_q        = 32'd1;
    logic [15:0] init_retry_timer_q   = 16'd0;
    logic [7:0]  init_cmd_retries_q   = 8'd0;
    logic [15:0] init_tot_retries_q   = 16'd0;
    logic        init_abort_pend_q    = 1'b0;
    logic        init_done_q          = 1'b0;
    logic        init_err_timeout_q   = 1'b0;
    logic        init_err_loc_axi_q   = 1'b0;
    logic        init_err_rem_axi_q   = 1'b0;
    logic        init_err_align_q     = 1'b0;
    logic [1:0]  init_last_resp_q     = 2'b00;
    logic [31:0] init_start_cyc_q     = 32'd0;
    logic [31:0] init_elapsed_cyc_q   = 32'd0;

    resp_state_e resp_st_q            = RESP_IDLE;
    logic [7:0]  resp_req_type_q      = 8'd0;
    logic [31:0] resp_req_id_q        = 32'd0;
    logic [7:0]  resp_beats_q         = 8'd1;
    logic [7:0]  resp_idx_q           = 8'd0;
    logic [31:0] resp_addr_q          = 32'd0;
    logic [31:0] resp_wdata_q         = 32'd0;
    logic [31:0] resp_rdata_q         = 32'd0;
    logic [1:0]  resp_code_q          = 2'b00;
    logic [31:0] resp_req_cnt_q       = 32'd0;
    logic        last_axil_wr_valid_q = 1'b0;
    logic [31:0] last_axil_wr_id_q    = 32'd0;
    logic [1:0]  last_axil_wr_resp_q  = 2'b00;

    // 2-client round-robin m_axi arbiter (switches only between completed bursts)
    logic        maxi_busy_q          = 1'b0;
    logic        maxi_owner_q         = 1'b0; // 0 = init, 1 = resp
    logic        maxi_last_resp_q     = 1'b0;

    assign m_axi_awsize  = 3'b101; // 32 bytes (256-bit)
    assign m_axi_awburst = 2'b01;  // INCR
    assign m_axi_awcache = 4'b0011;
    assign m_axi_awprot  = 3'b000;
    assign m_axi_wstrb   = 32'hFFFF_FFFF;
    assign m_axi_arsize  = 3'b101; // 32 bytes (256-bit)
    assign m_axi_arburst = 2'b01;  // INCR
    assign m_axi_arcache = 4'b0011;
    assign m_axi_arprot  = 3'b000;

    assign m_axil_awprot = 3'b000;
    assign m_axil_wstrb  = 4'hF;
    assign m_axil_arprot = 3'b000;

    txp_state_e   txp_st_q         = TXP_IDLE;
    txp_src_e     txp_src_q        = TXSRC_PRBS;
    logic [7:0]   txp_type_q       = PKT_PING;
    logic [31:0]  txp_seq_q        = 32'd0;
    logic [15:0]  txp_beats_q      = 16'd1;
    logic [15:0]  txp_bidx_q       = 16'd0;
    logic [31:0]  txp_arg0_q       = 32'd0;
    logic [31:0]  txp_arg1_q       = 32'd0;
    logic [31:0]  txp_arg2_q       = 32'd0;
    logic [255:0] txp_meta_beat_q  = 256'd0;
    logic [31:0]  txp_crc_q [0:3];
    logic         utx_pending_q    = 1'b0;
    logic         txp_init_done_p;
    logic         txp_resp_done_p;

    rxp_state_e   rxp_st_q              = RXP_WAIT_SOP;
    logic [7:0]   rxp_type_q            = 8'd0;
    logic [31:0]  rxp_seq_q             = 32'd0;
    logic [15:0]  rxp_beats_q           = 16'd0;
    logic [15:0]  rxp_bidx_q            = 16'd0;
    logic [31:0]  rxp_arg0_q            = 32'd0;
    logic [31:0]  rxp_arg1_q            = 32'd0;
    logic [31:0]  rxp_arg2_q            = 32'd0;
    logic         rxp_echo_en_q         = 1'b0;
    logic         rxp_pay_bad_q         = 1'b0;
    logic         rxp_rem_req_accept_q  = 1'b0;
    logic         rxp_rem_resp_accept_q = 1'b0;
    logic [31:0]  rxp_crc_q  [0:3];
    logic [31:0]  echo_crc_q [0:3];
    logic [3:0]   eop_lane_ok_q         = 4'h0;
    logic         eop_len_ok_q          = 1'b0;
    logic         rxp_deliver_req_p;
    logic         rxp_deliver_resp_p;

    wire rx_can_consume = (rxp_st_q != RXP_CHECK_EOP) && (rxp_st_q != RXP_EMIT_ECHO_EOP) &&
                          !rx_afifo_empty && !rx_afifo_rd_rst_busy;
    assign rx_afifo_rd_en = rx_can_consume;

    wire [31:0] ping_inflight = bench_sent_q - bench_pong_rcvd_q;

    // Forward declarations for BAR0/internal status wires read by local & remote CSR muxes
    wire [31:0] reg_link_status_ui;
    wire [31:0] reg_lane_map_ui;
    wire [31:0] reg_err_cnts_ui;
    wire [31:0] reg_bench_stat_ui;
    wire [31:0] reg_gpio_in_ui;
    wire [31:0] reg_icap_status_ui;
    wire [31:0] reg_rem_status_ui;

    // Single-port read/write muxes for init_buf and resp_buf BRAMs
    always_comb begin
        init_buf_we    = 1'b0;
        init_buf_waddr = 7'd0;
        init_buf_wdata = 256'd0;
        if (init_st_q == INIT_LOC_RD_R && maxi_busy_q && !maxi_owner_q) begin
            init_buf_we    = m_axi_rvalid && m_axi_rready;
            init_buf_waddr = init_idx_q[6:0];
            init_buf_wdata = m_axi_rdata;
        end else if (rxp_st_q == RXP_DATA && rx_can_consume && !rx_afifo_dout[259] &&
                     rxp_rem_resp_accept_q && init_st_q == INIT_WAIT_RESP &&
                     !axil_rem_abort_q && !init_abort_pend_q &&
                     rxp_seq_q == init_req_id_q &&
                     rxp_type_q == PKT_REM_AXI_RD_RESP &&
                     rxp_arg0_q[1:0] == 2'b00 &&
                     rxp_bidx_q < 16'd128) begin
            init_buf_we    = 1'b1;
            init_buf_waddr = rxp_bidx_q[6:0];
            init_buf_wdata = rx_afifo_dout[255:0];
        end

        init_buf_re    = 1'b0;
        init_buf_raddr = 7'd0;
        if (txp_src_q == TXSRC_INIT_BUF && (txp_st_q == TXP_SOP || txp_st_q == TXP_DATA)) begin
            if (txp_st_q == TXP_SOP && !tx_afifo_full) begin
                init_buf_re    = 1'b1;
                init_buf_raddr = 7'd0;
            end else if (txp_st_q == TXP_DATA && !tx_afifo_full) begin
                init_buf_re    = 1'b1;
                init_buf_raddr = txp_bidx_q[6:0] + 7'd1;
            end
        end else if (init_st_q == INIT_LOC_WR_AW) begin
            init_buf_re    = 1'b1;
            init_buf_raddr = 7'd0;
        end else if (init_st_q == INIT_LOC_WR_W && maxi_busy_q && !maxi_owner_q) begin
            init_buf_re    = m_axi_wvalid && m_axi_wready;
            init_buf_raddr = init_idx_q[6:0] + 7'd1;
        end

        resp_buf_we    = 1'b0;
        resp_buf_waddr = 7'd0;
        resp_buf_wdata = 256'd0;
        if (resp_st_q == RESP_AXI_RD_R && maxi_busy_q && maxi_owner_q) begin
            resp_buf_we    = m_axi_rvalid && m_axi_rready;
            resp_buf_waddr = resp_idx_q[6:0];
            resp_buf_wdata = m_axi_rdata;
        end else if (rxp_st_q == RXP_DATA && rx_can_consume && !rx_afifo_dout[259] &&
                     rxp_rem_req_accept_q && rxp_type_q == PKT_REM_AXI_WR_REQ &&
                     rxp_bidx_q < 16'd128 && resp_st_q == RESP_IDLE) begin
            resp_buf_we    = 1'b1;
            resp_buf_waddr = rxp_bidx_q[6:0];
            resp_buf_wdata = rx_afifo_dout[255:0];
        end

        resp_buf_re    = 1'b0;
        resp_buf_raddr = 7'd0;
        if (txp_src_q == TXSRC_RESP_BUF && (txp_st_q == TXP_SOP || txp_st_q == TXP_DATA)) begin
            if (txp_st_q == TXP_SOP && !tx_afifo_full) begin
                resp_buf_re    = 1'b1;
                resp_buf_raddr = 7'd0;
            end else if (txp_st_q == TXP_DATA && !tx_afifo_full) begin
                resp_buf_re    = 1'b1;
                resp_buf_raddr = txp_bidx_q[6:0] + 7'd1;
            end
        end else if (resp_st_q == RESP_AXI_WR_AW) begin
            resp_buf_re    = 1'b1;
            resp_buf_raddr = 7'd0;
        end else if (resp_st_q == RESP_AXI_WR_W && maxi_busy_q && maxi_owner_q) begin
            resp_buf_re    = m_axi_wvalid && m_axi_wready;
            resp_buf_raddr = resp_idx_q[6:0] + 7'd1;
        end
    end

    // Combinational m_axi channel mux selected strictly by registered maxi_busy_q & maxi_owner_q
    always_comb begin
        m_axi_awaddr  = 32'd0;
        m_axi_awlen   = 8'd0;
        m_axi_awvalid = 1'b0;
        m_axi_wdata   = 256'd0;
        m_axi_wlast   = 1'b0;
        m_axi_wvalid  = 1'b0;
        m_axi_bready  = 1'b0;
        m_axi_araddr  = 32'd0;
        m_axi_arlen   = 8'd0;
        m_axi_arvalid = 1'b0;
        m_axi_rready  = 1'b0;

        if (maxi_busy_q) begin
            if (!maxi_owner_q) begin
                m_axi_awaddr  = init_cur_loc_q;
                m_axi_awlen   = init_chunk_beats_q - 8'd1;
                m_axi_awvalid = (init_st_q == INIT_LOC_WR_AW);
                m_axi_wdata   = init_buf_rdata_q;
                m_axi_wlast   = (init_idx_q + 8'd1 == init_chunk_beats_q);
                m_axi_wvalid  = (init_st_q == INIT_LOC_WR_W);
                m_axi_bready  = (init_st_q == INIT_LOC_WR_B);
                m_axi_araddr  = init_cur_loc_q;
                m_axi_arlen   = init_chunk_beats_q - 8'd1;
                m_axi_arvalid = (init_st_q == INIT_LOC_RD_AR);
                m_axi_rready  = (init_st_q == INIT_LOC_RD_R);
            end else begin
                m_axi_awaddr  = resp_addr_q;
                m_axi_awlen   = resp_beats_q - 8'd1;
                m_axi_awvalid = (resp_st_q == RESP_AXI_WR_AW);
                m_axi_wdata   = resp_buf_rdata_q;
                m_axi_wlast   = (resp_idx_q + 8'd1 == resp_beats_q);
                m_axi_wvalid  = (resp_st_q == RESP_AXI_WR_W);
                m_axi_bready  = (resp_st_q == RESP_AXI_WR_B);
                m_axi_araddr  = resp_addr_q;
                m_axi_arlen   = resp_beats_q - 8'd1;
                m_axi_arvalid = (resp_st_q == RESP_AXI_RD_AR);
                m_axi_rready  = (resp_st_q == RESP_AXI_RD_R);
            end
        end
    end

    wire tx_init_active  = (txp_st_q != TXP_IDLE) &&
                           (txp_src_q == TXSRC_INIT_BUF || txp_src_q == TXSRC_INIT_META);
    wire init_wants_maxi = !axil_rem_abort_q && !init_abort_pend_q &&
                           ((init_st_q == INIT_LOC_RD_AR) || (init_st_q == INIT_LOC_WR_AW));
    wire resp_wants_maxi = (resp_st_q == RESP_AXI_RD_AR) || (resp_st_q == RESP_AXI_WR_AW);

    wire txp_can_start  = !tx_afifo_prog_full && !tx_afifo_wr_rst_busy && rx_stat_ui.ch_up &&
                          (txp_st_q == TXP_IDLE) && echo_empty && rx_stat_ui.rem_rx_rdy;
    wire txp_grant_resp = txp_can_start && (resp_st_q == RESP_REQ_TX);
    wire txp_grant_init = txp_can_start && !axil_rem_abort_q && !init_abort_pend_q &&
                          (resp_st_q != RESP_REQ_TX) && (init_st_q == INIT_REQ_TX);

    // TX Packet Engine (Priority: echo_fifo > resp_tx > init_tx > user_tx > bench)
    always_ff @(posedge clk) begin
        if (fifo_rst_ui) begin
            txp_st_q            <= TXP_IDLE;
            txp_src_q           <= TXSRC_PRBS;
            tx_afifo_wr_en      <= 1'b0;
            echo_rd_en          <= 1'b0;
            utx_rd_en           <= 1'b0;
            utx_pending_q       <= 1'b0;
            bench_busy_q        <= 1'b0;
            bench_done_q        <= 1'b0;
            bench_sent_q        <= 32'd0;
            bench_start_cyc_q   <= 32'd0;
            bench_elapsed_cyc_q <= 32'd0;
            tx_pkt_cnt_q        <= 32'd0;
            txp_init_done_p     <= 1'b0;
            txp_resp_done_p     <= 1'b0;
        end else begin
            tx_afifo_wr_en  <= 1'b0;
            echo_rd_en      <= 1'b0;
            utx_rd_en       <= 1'b0;
            txp_init_done_p <= 1'b0;
            txp_resp_done_p <= 1'b0;

            if (ui_clr_cnt) tx_pkt_cnt_q <= 32'd0;
            if (axil_utx_send_q) utx_pending_q <= 1'b1;

            if ((axil_bench_start_q || vio_bench_pulse) && !bench_busy_q) begin
                bench_busy_q      <= 1'b1;
                bench_done_q      <= 1'b0;
                bench_sent_q      <= 32'd0;
                bench_start_cyc_q <= ui_cyc_q;
                if (vio_bench_pulse) begin
                    run_bench_beats_q <= 16'd16;
                    run_bench_mode_q  <= PKT_PING;
                    run_bench_total_q <= 32'd16384;
                end else begin
                    run_bench_beats_q <= bench_beats_q;
                    run_bench_mode_q  <= bench_mode_q;
                    run_bench_total_q <= bench_total_pkts_q;
                end
            end

            if (bench_busy_q) begin
                if (run_bench_mode_q == PKT_PING) begin
                    if (bench_sent_q >= run_bench_total_q && bench_pong_rcvd_q >= run_bench_total_q) begin
                        bench_busy_q        <= 1'b0;
                        bench_done_q        <= 1'b1;
                        bench_elapsed_cyc_q <= ui_cyc_q - bench_start_cyc_q;
                    end
                end else begin
                    if (bench_sent_q >= run_bench_total_q && txp_st_q == TXP_IDLE) begin
                        bench_busy_q        <= 1'b0;
                        bench_done_q        <= 1'b1;
                        bench_elapsed_cyc_q <= ui_cyc_q - bench_start_cyc_q;
                    end
                end
            end

            case (txp_st_q)
                TXP_IDLE: begin
                    if (!tx_afifo_prog_full && !tx_afifo_wr_rst_busy && rx_stat_ui.ch_up) begin
                        if (!echo_empty) begin
                            tx_afifo_wr_en <= 1'b1;
                            tx_afifo_din   <= echo_dout;
                            echo_rd_en     <= 1'b1;
                            tx_pkt_cnt_q   <= tx_pkt_cnt_q + 32'd1;
                            if (!(echo_dout[259] && echo_dout[7:0] == BLK_EOP)) begin
                                txp_st_q <= TXP_ECHO_STREAM;
                            end
                        end else if (resp_st_q == RESP_REQ_TX && rx_stat_ui.rem_rx_rdy) begin
                            txp_seq_q <= resp_req_id_q;
                            if (resp_req_type_q == PKT_REM_AXI_WR_REQ) begin
                                txp_src_q       <= TXSRC_RESP_META;
                                txp_type_q      <= PKT_REM_AXI_WR_ACK;
                                txp_beats_q     <= 16'd1;
                                txp_arg0_q      <= {30'd0, resp_code_q};
                                txp_arg1_q      <= 32'd0;
                                txp_arg2_q      <= 32'h64B6_6B21;
                                txp_meta_beat_q <= {192'd0, 30'd0, resp_code_q, resp_req_id_q};
                            end else if (resp_req_type_q == PKT_REM_AXI_RD_REQ) begin
                                if (resp_code_q == 2'b00) begin
                                    txp_src_q   <= TXSRC_RESP_BUF;
                                    txp_beats_q <= {8'd0, resp_beats_q};
                                end else begin
                                    txp_src_q   <= TXSRC_RESP_META;
                                    txp_beats_q <= 16'd1;
                                end
                                txp_type_q      <= PKT_REM_AXI_RD_RESP;
                                txp_arg0_q      <= {30'd0, resp_code_q};
                                txp_arg1_q      <= resp_addr_q;
                                txp_arg2_q      <= 32'h64B6_6B23;
                                txp_meta_beat_q <= 256'd0;
                            end else begin
                                txp_src_q       <= TXSRC_RESP_META;
                                txp_type_q      <= PKT_REM_AXIL_RESP;
                                txp_beats_q     <= 16'd1;
                                txp_arg0_q      <= {30'd0, resp_code_q};
                                txp_arg1_q      <= resp_rdata_q;
                                txp_arg2_q      <= 32'h64B6_6B25;
                                txp_meta_beat_q <= {160'd0, resp_rdata_q, 30'd0, resp_code_q, resp_req_id_q};
                            end
                            txp_st_q <= TXP_SOP;
                        end else if (init_st_q == INIT_REQ_TX && !axil_rem_abort_q && !init_abort_pend_q &&
                                     rx_stat_ui.rem_rx_rdy) begin
                            txp_seq_q <= init_req_id_q;
                            if (init_op_q == REM_OP_AXI_WRITE) begin
                                txp_src_q       <= TXSRC_INIT_BUF;
                                txp_type_q      <= PKT_REM_AXI_WR_REQ;
                                txp_beats_q     <= {8'd0, init_chunk_beats_q};
                                txp_arg0_q      <= init_cur_rem_q;
                                txp_arg1_q      <= init_cur_loc_q;
                                txp_arg2_q      <= 32'h64B6_6B20;
                                txp_meta_beat_q <= 256'd0;
                            end else if (init_op_q == REM_OP_AXI_READ) begin
                                txp_src_q       <= TXSRC_INIT_META;
                                txp_type_q      <= PKT_REM_AXI_RD_REQ;
                                txp_beats_q     <= 16'd1;
                                txp_arg0_q      <= init_cur_rem_q;
                                txp_arg1_q      <= {24'd0, init_chunk_beats_q};
                                txp_arg2_q      <= 32'h64B6_6B22;
                                txp_meta_beat_q <= {160'd0, 24'd0, init_chunk_beats_q, init_cur_rem_q, init_req_id_q};
                            end else begin
                                txp_src_q       <= TXSRC_INIT_META;
                                txp_type_q      <= PKT_REM_AXIL_REQ;
                                txp_beats_q     <= 16'd1;
                                txp_arg0_q      <= {(init_op_q == REM_OP_AXIL_WRITE), 15'd0, init_cur_rem_q[15:0]};
                                txp_arg1_q      <= init_axil_wdata_q;
                                txp_arg2_q      <= 32'h64B6_6B24;
                                txp_meta_beat_q <= {160'd0, init_axil_wdata_q,
                                                    (init_op_q == REM_OP_AXIL_WRITE), 15'd0, init_cur_rem_q[15:0],
                                                    init_req_id_q};
                            end
                            txp_st_q <= TXP_SOP;
                        end else if (utx_pending_q && !utx_empty && rx_stat_ui.rem_rx_rdy) begin
                            utx_pending_q <= 1'b0;
                            txp_src_q     <= TXSRC_USER;
                            txp_type_q    <= PKT_USER;
                            txp_seq_q     <= tx_pkt_cnt_q;
                            txp_beats_q   <= (axil_utx_beats_q == 16'd0) ? 16'd1 : axil_utx_beats_q;
                            txp_arg0_q    <= axil_utx_arg0_q;
                            txp_arg1_q    <= 32'h64B6_6B01;
                            txp_arg2_q    <= tx_pkt_cnt_q ^ axil_utx_arg0_q;
                            txp_st_q      <= TXP_SOP;
                        end else if (bench_busy_q && (bench_sent_q < run_bench_total_q) && rx_stat_ui.rem_rx_rdy &&
                                     ((run_bench_mode_q != PKT_PING) || (ping_inflight < 32'd8))) begin
                            txp_src_q    <= TXSRC_PRBS;
                            txp_type_q   <= run_bench_mode_q;
                            txp_seq_q    <= bench_sent_q;
                            txp_beats_q  <= (run_bench_beats_q == 16'd0) ? 16'd1 :
                                            ((run_bench_beats_q > 16'd256) ? 16'd256 : run_bench_beats_q);
                            txp_arg0_q   <= ui_cyc_q;
                            txp_arg1_q   <= 32'h64B6_6B01;
                            txp_arg2_q   <= bench_sent_q ^ ui_cyc_q;
                            bench_sent_q <= bench_sent_q + 32'd1;
                            txp_st_q     <= TXP_SOP;
                        end
                    end
                end
                TXP_ECHO_STREAM: begin
                    if (!echo_empty && !tx_afifo_full) begin
                        tx_afifo_wr_en <= 1'b1;
                        tx_afifo_din   <= echo_dout;
                        echo_rd_en     <= 1'b1;
                        if (echo_dout[259] && echo_dout[7:0] == BLK_EOP) begin
                            txp_st_q <= TXP_IDLE;
                        end
                    end
                end
                TXP_SOP: begin
                    if (!tx_afifo_full) begin
                        logic [255:0] sop_w;
                        sop_w = {
                            {txp_arg2_q,             24'h55AA55, BLK_SOP},
                            {txp_arg1_q,             24'hAA55AA, BLK_SOP},
                            {txp_arg0_q,             16'hA55A,   8'h55, BLK_SOP},
                            {txp_seq_q, txp_beats_q, txp_type_q, BLK_SOP}
                        };
                        tx_afifo_wr_en <= 1'b1;
                        tx_afifo_din   <= {1'b1, 3'b000, sop_w};
                        for (int k = 0; k < 4; k++) begin
                            txp_crc_q[k] <= crc32_next64(32'hFFFF_FFFF, sop_w[k*64 +: 64]);
                        end
                        txp_bidx_q <= 16'd0;
                        txp_st_q   <= TXP_DATA;
                    end
                end
                TXP_DATA: begin
                    if (!tx_afifo_full && ((txp_src_q != TXSRC_USER) || !utx_empty)) begin
                        logic [255:0] pay_w;
                        case (txp_src_q)
                            TXSRC_USER: begin
                                pay_w     = utx_dout[255:0];
                                utx_rd_en <= 1'b1;
                            end
                            TXSRC_RESP_META, TXSRC_INIT_META: begin
                                pay_w = txp_meta_beat_q;
                            end
                            TXSRC_RESP_BUF: begin
                                pay_w = resp_buf_rdata_q;
                            end
                            TXSRC_INIT_BUF: begin
                                pay_w = init_buf_rdata_q;
                            end
                            default: begin
                                pay_w = prbs_payload(txp_seq_q, txp_bidx_q);
                            end
                        endcase
                        tx_afifo_wr_en <= 1'b1;
                        tx_afifo_din   <= {1'b0, 3'b000, pay_w};
                        for (int k = 0; k < 4; k++) begin
                            txp_crc_q[k] <= crc32_next64(txp_crc_q[k], pay_w[k*64 +: 64]);
                        end
                        if (txp_bidx_q + 16'd1 >= txp_beats_q) begin
                            txp_st_q <= TXP_EOP;
                        end else begin
                            txp_bidx_q <= txp_bidx_q + 16'd1;
                        end
                    end
                end
                TXP_EOP: begin
                    if (!tx_afifo_full) begin
                        logic [255:0] eop_w;
                        eop_w = {
                            {~txp_crc_q[3], 16'hBEEF,        8'hE3, BLK_EOP},
                            {~txp_crc_q[2], 16'hCAFE,        8'hE2, BLK_EOP},
                            {~txp_crc_q[1], txp_beats_q,     8'hE1, BLK_EOP},
                            {~txp_crc_q[0], txp_seq_q[15:0], 8'hE0, BLK_EOP}
                        };
                        tx_afifo_wr_en <= 1'b1;
                        tx_afifo_din   <= {1'b1, 3'b000, eop_w};
                        tx_pkt_cnt_q   <= tx_pkt_cnt_q + 32'd1;
                        if (txp_src_q == TXSRC_RESP_META || txp_src_q == TXSRC_RESP_BUF) begin
                            txp_resp_done_p <= 1'b1;
                        end else if (txp_src_q == TXSRC_INIT_META || txp_src_q == TXSRC_INIT_BUF) begin
                            txp_init_done_p <= 1'b1;
                        end
                        txp_src_q <= TXSRC_PRBS;
                        txp_st_q  <= TXP_IDLE;
                    end
                end
                default: txp_st_q <= TXP_IDLE;
            endcase
        end
    end

    // Pipelined RX packet verifier + CRC-gated delivery to Initiator & Responder
    always_ff @(posedge clk) begin
        if (fifo_rst_ui) begin
            rxp_st_q              <= RXP_WAIT_SOP;
            echo_wr_en            <= 1'b0;
            urx_wr_en             <= 1'b0;
            rx_pkt_ok_cnt_q       <= 32'd0;
            pong_rx_cnt_q         <= 32'd0;
            bench_pong_rcvd_q     <= 32'd0;
            crc_err_cnt_q         <= 16'd0;
            payload_err_cnt_q     <= 14'd0;
            last_rtt_cyc_q        <= 16'd0;
            eop_lane_ok_q         <= 4'h0;
            eop_len_ok_q          <= 1'b0;
            rxp_rem_req_accept_q  <= 1'b0;
            rxp_rem_resp_accept_q <= 1'b0;
            rxp_deliver_req_p     <= 1'b0;
            rxp_deliver_resp_p    <= 1'b0;
        end else begin
            echo_wr_en         <= 1'b0;
            urx_wr_en          <= 1'b0;
            rxp_deliver_req_p  <= 1'b0;
            rxp_deliver_resp_p <= 1'b0;

            if (ui_clr_cnt) begin
                rx_pkt_ok_cnt_q   <= 32'd0;
                pong_rx_cnt_q     <= 32'd0;
                crc_err_cnt_q     <= 16'd0;
                payload_err_cnt_q <= 14'd0;
            end
            if ((axil_bench_start_q || vio_bench_pulse) && !bench_busy_q) begin
                bench_pong_rcvd_q <= 32'd0;
                payload_err_cnt_q <= 14'd0;
            end

            if (init_st_q != INIT_WAIT_RESP || axil_rem_abort_q || init_abort_pend_q) begin
                rxp_rem_resp_accept_q <= 1'b0;
            end

            if (rxp_st_q == RXP_CHECK_EOP) begin
                logic crc_ok;
                crc_ok = (&eop_lane_ok_q) && eop_len_ok_q;
                if (crc_ok) begin
                    rx_pkt_ok_cnt_q <= rx_pkt_ok_cnt_q + 32'd1;
                    if (rxp_pay_bad_q && payload_err_cnt_q != 14'h3FFF) begin
                        payload_err_cnt_q <= payload_err_cnt_q + 14'd1;
                    end
                    if (rxp_type_q == PKT_PONG) begin
                        logic [31:0] rtt_full;
                        rtt_full          = ui_cyc_q - rxp_arg0_q;
                        last_rtt_cyc_q    <= (rtt_full > 32'hFFFF) ? 16'hFFFF : rtt_full[15:0];
                        pong_rx_cnt_q     <= pong_rx_cnt_q + 32'd1;
                        bench_pong_rcvd_q <= bench_pong_rcvd_q + 32'd1;
                    end
                    if (rxp_rem_req_accept_q && resp_st_q == RESP_IDLE) begin
                        rxp_deliver_req_p <= 1'b1;
                    end
                    if (rxp_rem_resp_accept_q && init_st_q == INIT_WAIT_RESP &&
                        !axil_rem_abort_q && !init_abort_pend_q && rxp_seq_q == init_req_id_q) begin
                        rxp_deliver_resp_p <= 1'b1;
                    end
                end else begin
                    if (crc_err_cnt_q != 16'hFFFF) crc_err_cnt_q <= crc_err_cnt_q + 16'd1;
                end
                rxp_rem_req_accept_q  <= 1'b0;
                rxp_rem_resp_accept_q <= 1'b0;

                if (rxp_echo_en_q) begin
                    if (!crc_ok) echo_crc_q[0] <= echo_crc_q[0] ^ 32'hDEAD_BEEF;
                    rxp_st_q <= RXP_EMIT_ECHO_EOP;
                end else begin
                    rxp_st_q <= RXP_WAIT_SOP;
                end
            end else if (rxp_st_q == RXP_EMIT_ECHO_EOP) begin
                if (!echo_full) begin
                    echo_wr_en <= 1'b1;
                    echo_din   <= {
                        1'b1, 3'b000,
                        {~echo_crc_q[3], 16'hBEEF,        8'hE3, BLK_EOP},
                        {~echo_crc_q[2], 16'hCAFE,        8'hE2, BLK_EOP},
                        {~echo_crc_q[1], rxp_beats_q,     8'hE1, BLK_EOP},
                        {~echo_crc_q[0], rxp_seq_q[15:0], 8'hE0, BLK_EOP}
                    };
                    rxp_st_q <= RXP_WAIT_SOP;
                end
            end else if (rx_can_consume) begin
                logic         is_ctrl;
                logic [255:0] w;
                is_ctrl = rx_afifo_dout[259];
                w       = rx_afifo_dout[255:0];

                if (is_ctrl && w[7:0] == BLK_SOP && w[71:64] == BLK_SOP &&
                    w[135:128] == BLK_SOP && w[199:192] == BLK_SOP) begin
                    logic [7:0]  ptype;
                    logic [15:0] pbeats;
                    logic [31:0] pseq, parg0, parg1, parg2;
                    logic        do_echo, is_rem_req, is_exp_resp;
                    ptype   = w[15:8];
                    pbeats  = w[31:16];
                    pseq    = w[63:32];
                    parg0   = w[127:96];
                    parg1   = w[191:160];
                    parg2   = w[255:224];
                    do_echo = (ptype == PKT_PING) && !eff_ctrl_ui[7] && !echo_prog_full;

                    is_rem_req = (ptype == PKT_REM_AXI_WR_REQ ||
                                  ptype == PKT_REM_AXI_RD_REQ ||
                                  ptype == PKT_REM_AXIL_REQ) &&
                                 (resp_st_q == RESP_IDLE) &&
                                 (pbeats >= 16'd1) && (pbeats <= 16'd128);

                    is_exp_resp = (init_st_q == INIT_WAIT_RESP) && !axil_rem_abort_q && !init_abort_pend_q &&
                                  (pseq == init_req_id_q) && (
                        (init_op_q == REM_OP_AXI_WRITE && ptype == PKT_REM_AXI_WR_ACK && pbeats == 16'd1) ||
                        (init_op_q == REM_OP_AXI_READ  && ptype == PKT_REM_AXI_RD_RESP &&
                         ((pbeats == {8'd0, init_chunk_beats_q}) || (parg0[1:0] != 2'b00 && pbeats == 16'd1))) ||
                        ((init_op_q == REM_OP_AXIL_READ || init_op_q == REM_OP_AXIL_WRITE) &&
                         ptype == PKT_REM_AXIL_RESP && pbeats == 16'd1)
                    );

                    rxp_type_q            <= ptype;
                    rxp_beats_q           <= pbeats;
                    rxp_seq_q             <= pseq;
                    rxp_arg0_q            <= parg0;
                    rxp_arg1_q            <= parg1;
                    rxp_arg2_q            <= parg2;
                    rxp_bidx_q            <= 16'd0;
                    rxp_echo_en_q         <= do_echo;
                    rxp_pay_bad_q         <= 1'b0;
                    rxp_rem_req_accept_q  <= is_rem_req;
                    rxp_rem_resp_accept_q <= is_exp_resp;

                    for (int k = 0; k < 4; k++) begin
                        rxp_crc_q[k] <= crc32_next64(32'hFFFF_FFFF, w[k*64 +: 64]);
                    end

                    if (do_echo) begin
                        logic [255:0] echo_sop;
                        echo_sop = {
                            {pseq ^ parg0,  24'h55AA55, BLK_SOP},
                            {32'h64B6_6B02, 24'hAA55AA, BLK_SOP},
                            {parg0,         16'hA55A,   8'h55, BLK_SOP},
                            {pseq, pbeats,  PKT_PONG,   BLK_SOP}
                        };
                        echo_wr_en <= 1'b1;
                        echo_din   <= {1'b1, 3'b000, echo_sop};
                        for (int k = 0; k < 4; k++) begin
                            echo_crc_q[k] <= crc32_next64(32'hFFFF_FFFF, echo_sop[k*64 +: 64]);
                        end
                    end
                    rxp_st_q <= RXP_DATA;
                end else if (rxp_st_q == RXP_DATA) begin
                    if (!is_ctrl) begin
                        for (int k = 0; k < 4; k++) begin
                            rxp_crc_q[k] <= crc32_next64(rxp_crc_q[k], w[k*64 +: 64]);
                        end
                        if (rxp_type_q == PKT_PING || rxp_type_q == PKT_PONG || rxp_type_q == PKT_STREAM) begin
                            if (w != prbs_payload(rxp_seq_q, rxp_bidx_q)) begin
                                rxp_pay_bad_q <= 1'b1;
                            end
                        end
                        if (rxp_type_q == PKT_USER && !urx_full) begin
                            urx_wr_en <= 1'b1;
                            urx_din   <= {(rxp_bidx_q + 16'd1 >= rxp_beats_q), 3'b000, w};
                        end
                        if (rxp_echo_en_q && !echo_full) begin
                            echo_wr_en <= 1'b1;
                            echo_din   <= {1'b0, 3'b000, w};
                            for (int k = 0; k < 4; k++) begin
                                echo_crc_q[k] <= crc32_next64(echo_crc_q[k], w[k*64 +: 64]);
                            end
                        end
                        rxp_bidx_q <= rxp_bidx_q + 16'd1;
                    end else if (w[7:0] == BLK_EOP && w[71:64] == BLK_EOP &&
                                 w[135:128] == BLK_EOP && w[199:192] == BLK_EOP) begin
                        eop_lane_ok_q[0] <= (w[63:32]   == ~rxp_crc_q[0]);
                        eop_lane_ok_q[1] <= (w[127:96]  == ~rxp_crc_q[1]);
                        eop_lane_ok_q[2] <= (w[191:160] == ~rxp_crc_q[2]);
                        eop_lane_ok_q[3] <= (w[255:224] == ~rxp_crc_q[3]);
                        eop_len_ok_q     <= (rxp_bidx_q == rxp_beats_q);
                        rxp_st_q         <= RXP_CHECK_EOP;
                    end else begin
                        if (crc_err_cnt_q != 16'hFFFF) crc_err_cnt_q <= crc_err_cnt_q + 16'd1;
                        rxp_rem_req_accept_q  <= 1'b0;
                        rxp_rem_resp_accept_q <= 1'b0;
                        rxp_st_q              <= RXP_WAIT_SOP;
                    end
                end
            end
        end
    end

    // Remote Bridge Initiator, Responder & m_axi/m_axil Master State Machines
    // (Reset strictly on !aresetn so an in-flight AXI4/AXIL burst is never severed mid-handshake)
    logic        rem_icap_wr_wbstar_p;
    logic [31:0] rem_icap_wbstar_val;
    logic        rem_icap_wr_unlock_p;
    logic [31:0] rem_icap_unlock_val;
    logic        rem_icap_wr_ctrl_p;
    logic [31:0] rem_icap_ctrl_val;

    always_ff @(posedge clk) begin
        if (!aresetn) begin
            init_st_q            <= INIT_IDLE;
            init_op_q            <= REM_OP_NONE;
            init_cur_loc_q       <= 32'd0;
            init_cur_rem_q       <= 32'd0;
            init_loc_end_q       <= 33'd0;
            init_rem_end_q       <= 33'd0;
            init_len_align_ok_q  <= 1'b0;
            init_beats_left_q    <= 20'd0;
            init_chunk_beats_q   <= 8'd1;
            init_idx_q           <= 8'd0;
            init_axil_wdata_q    <= 32'd0;
            init_req_id_q        <= 32'd1;
            init_retry_timer_q   <= 16'd0;
            init_cmd_retries_q   <= 8'd0;
            init_tot_retries_q   <= 16'd0;
            init_abort_pend_q    <= 1'b0;
            init_done_q          <= 1'b0;
            init_err_timeout_q   <= 1'b0;
            init_err_loc_axi_q   <= 1'b0;
            init_err_rem_axi_q   <= 1'b0;
            init_err_align_q     <= 1'b0;
            init_last_resp_q     <= 2'b00;
            init_start_cyc_q     <= 32'd0;
            init_elapsed_cyc_q   <= 32'd0;
            reg_rem_axil_rdata_q <= 32'd0;

            resp_st_q            <= RESP_IDLE;
            resp_req_type_q      <= 8'd0;
            resp_req_id_q        <= 32'd0;
            resp_beats_q         <= 8'd1;
            resp_idx_q           <= 8'd0;
            resp_addr_q          <= 32'd0;
            resp_wdata_q         <= 32'd0;
            resp_rdata_q         <= 32'd0;
            resp_code_q          <= 2'b00;
            resp_req_cnt_q       <= 32'd0;
            last_axil_wr_valid_q <= 1'b0;
            last_axil_wr_id_q    <= 32'd0;
            last_axil_wr_resp_q  <= 2'b00;

            maxi_busy_q          <= 1'b0;
            maxi_owner_q         <= 1'b0;
            maxi_last_resp_q     <= 1'b0;

            m_axil_awaddr        <= 32'd0;
            m_axil_awvalid       <= 1'b0;
            m_axil_wdata         <= 32'd0;
            m_axil_wvalid        <= 1'b0;
            m_axil_bready        <= 1'b0;
            m_axil_araddr        <= 32'd0;
            m_axil_arvalid       <= 1'b0;
            m_axil_rready        <= 1'b0;

            rem_icap_wr_wbstar_p <= 1'b0;
            rem_icap_wbstar_val  <= 32'd0;
            rem_icap_wr_unlock_p <= 1'b0;
            rem_icap_unlock_val  <= 32'd0;
            rem_icap_wr_ctrl_p   <= 1'b0;
            rem_icap_ctrl_val    <= 32'd0;
        end else begin
            rem_icap_wr_wbstar_p <= 1'b0;
            rem_icap_wr_unlock_p <= 1'b0;
            rem_icap_wr_ctrl_p   <= 1'b0;

            if (ui_clr_cnt) begin
                init_tot_retries_q <= 16'd0;
            end
            if (!rx_stat_ui.ch_up) begin
                last_axil_wr_valid_q <= 1'b0;
            end

            // m_axi burst grant when idle
            if (!maxi_busy_q) begin
                if (init_wants_maxi && (!resp_wants_maxi || maxi_last_resp_q)) begin
                    maxi_busy_q      <= 1'b1;
                    maxi_owner_q     <= 1'b0;
                    maxi_last_resp_q <= 1'b0;
                end else if (resp_wants_maxi) begin
                    maxi_busy_q      <= 1'b1;
                    maxi_owner_q     <= 1'b1;
                    maxi_last_resp_q <= 1'b1;
                end
            end

            // Host abort request: defer whenever init_* owns an active m_axi burst OR txp is actively
            // streaming init_buf/meta so init_buf is never overwritten mid-packet!
            if (axil_rem_abort_q) begin
                if ((maxi_busy_q && !maxi_owner_q) || (init_st_q == INIT_WAIT_TX) || tx_init_active) begin
                    init_abort_pend_q <= 1'b1;
                end else begin
                    init_st_q          <= INIT_IDLE;
                    init_abort_pend_q  <= 1'b0;
                    init_done_q        <= 1'b0;
                    init_err_timeout_q <= 1'b0;
                    init_err_loc_axi_q <= 1'b0;
                    init_err_rem_axi_q <= 1'b0;
                    init_err_align_q   <= 1'b0;
                    init_last_resp_q   <= 2'b00;
                    init_cmd_retries_q <= 8'd0;
                end
            end else if (init_abort_pend_q && init_st_q == INIT_IDLE &&
                         !(maxi_busy_q && !maxi_owner_q) && !tx_init_active) begin
                init_abort_pend_q  <= 1'b0;
                init_done_q        <= 1'b0;
                init_err_timeout_q <= 1'b0;
                init_err_loc_axi_q <= 1'b0;
                init_err_rem_axi_q <= 1'b0;
                init_err_align_q   <= 1'b0;
                init_last_resp_q   <= 2'b00;
                init_cmd_retries_q <= 8'd0;
            end

            // ---------------- Initiator FSM ----------------
            case (init_st_q)
                INIT_IDLE: begin
                    if (axil_rem_start_q && !axil_rem_abort_q && !tx_init_active) begin
                        init_abort_pend_q   <= 1'b0;
                        init_done_q         <= 1'b0;
                        init_err_timeout_q  <= 1'b0;
                        init_err_loc_axi_q  <= 1'b0;
                        init_err_rem_axi_q  <= 1'b0;
                        init_err_align_q    <= 1'b0;
                        init_last_resp_q    <= 2'b00;
                        init_cmd_retries_q  <= 8'd0;
                        init_start_cyc_q    <= ui_cyc_q;
                        init_op_q           <= axil_rem_op_q;
                        // Stage 0: unconditionally latch operands + compute 33-bit end addresses
                        // directly into flip-flops (cuts 10-LUT CARRY8->CE cone down to 3 levels!).
                        init_cur_loc_q      <= reg_rem_loc_addr_q;
                        init_cur_rem_q      <= reg_rem_rem_addr_q;
                        init_axil_wdata_q   <= reg_rem_axil_wdata_q;
                        init_beats_left_q   <= reg_rem_byte_len_q[24:5];
                        init_loc_end_q      <= {1'b0, reg_rem_loc_addr_q} + {1'b0, reg_rem_byte_len_q};
                        init_rem_end_q      <= {1'b0, reg_rem_rem_addr_q} + {1'b0, reg_rem_byte_len_q};
                        init_len_align_ok_q <= (reg_rem_loc_addr_q[4:0] == 5'd0) &&
                                               (reg_rem_rem_addr_q[4:0] == 5'd0) &&
                                               (reg_rem_byte_len_q != 32'd0) &&
                                               (reg_rem_byte_len_q[4:0] == 5'd0) &&
                                               ((reg_rem_byte_len_q[31:24] == 8'h00) ||
                                                (reg_rem_byte_len_q == 32'h0100_0000));
                        init_st_q           <= INIT_VALIDATE;
                    end
                end

                INIT_VALIDATE: begin
                    if (init_abort_pend_q || axil_rem_abort_q) begin
                        init_abort_pend_q  <= 1'b0;
                        init_done_q        <= 1'b0;
                        init_err_timeout_q <= 1'b0;
                        init_err_loc_axi_q <= 1'b0;
                        init_err_rem_axi_q <= 1'b0;
                        init_err_align_q   <= 1'b0;
                        init_last_resp_q   <= 2'b00;
                        init_cmd_retries_q <= 8'd0;
                        init_st_q          <= INIT_IDLE;
                    end else if (!rx_stat_ui.ch_up || !rx_stat_ui.rem_ch_up) begin
                        init_err_timeout_q <= 1'b1;
                        init_elapsed_cyc_q <= 32'd0;
                        init_st_q          <= INIT_IDLE;
                    end else if (init_op_q == REM_OP_AXI_WRITE || init_op_q == REM_OP_AXI_READ) begin
                        if (!init_len_align_ok_q ||
                            !valid_registered_window(init_cur_loc_q, init_loc_end_q) ||
                            !valid_registered_window(init_cur_rem_q, init_rem_end_q)) begin
                            init_err_align_q   <= 1'b1;
                            init_elapsed_cyc_q <= 32'd0;
                            init_st_q          <= INIT_IDLE;
                        end else begin
                            init_st_q <= INIT_PREP_CHUNK;
                        end
                    end else if (init_op_q == REM_OP_AXIL_READ || init_op_q == REM_OP_AXIL_WRITE) begin
                        if (init_cur_rem_q[1:0] != 2'b00 || init_cur_rem_q[31:16] != 16'd0) begin
                            init_err_align_q   <= 1'b1;
                            init_elapsed_cyc_q <= 32'd0;
                            init_st_q          <= INIT_IDLE;
                        end else begin
                            init_chunk_beats_q <= 8'd1;
                            init_req_id_q      <= (init_req_id_q == 32'hFFFF_FFFF) ? 32'd1 : (init_req_id_q + 32'd1);
                            init_st_q          <= INIT_REQ_TX;
                        end
                    end else begin
                        init_err_align_q   <= 1'b1;
                        init_elapsed_cyc_q <= 32'd0;
                        init_st_q          <= INIT_IDLE;
                    end
                end

                INIT_PREP_CHUNK: begin
                    if (init_abort_pend_q || axil_rem_abort_q) begin
                        init_abort_pend_q  <= 1'b0;
                        init_done_q        <= 1'b0;
                        init_err_timeout_q <= 1'b0;
                        init_err_loc_axi_q <= 1'b0;
                        init_err_rem_axi_q <= 1'b0;
                        init_err_align_q   <= 1'b0;
                        init_last_resp_q   <= 2'b00;
                        init_cmd_retries_q <= 8'd0;
                        init_st_q          <= INIT_IDLE;
                    end else begin
                        init_chunk_beats_q <= calc_chunk_beats(init_cur_loc_q, init_cur_rem_q, init_beats_left_q);
                        init_idx_q         <= 8'd0;
                        init_req_id_q      <= (init_req_id_q == 32'hFFFF_FFFF) ? 32'd1 : (init_req_id_q + 32'd1);
                        if (init_op_q == REM_OP_AXI_WRITE) begin
                            init_st_q <= INIT_LOC_RD_AR;
                        end else begin
                            init_st_q <= INIT_REQ_TX;
                        end
                    end
                end

                INIT_LOC_RD_AR: begin
                    if (maxi_busy_q && !maxi_owner_q && m_axi_arready) begin
                        init_idx_q <= 8'd0;
                        init_st_q  <= INIT_LOC_RD_R;
                    end
                end

                INIT_LOC_RD_R: begin
                    if (maxi_busy_q && !maxi_owner_q && m_axi_rvalid) begin
                        if (m_axi_rresp != 2'b00) begin
                            init_err_loc_axi_q <= 1'b1;
                            init_last_resp_q   <= m_axi_rresp;
                        end
                        if (m_axi_rlast || (init_idx_q + 8'd1 == init_chunk_beats_q)) begin
                            maxi_busy_q <= 1'b0;
                            if (init_abort_pend_q || axil_rem_abort_q) begin
                                init_abort_pend_q  <= 1'b0;
                                init_done_q        <= 1'b0;
                                init_err_timeout_q <= 1'b0;
                                init_err_loc_axi_q <= 1'b0;
                                init_err_rem_axi_q <= 1'b0;
                                init_err_align_q   <= 1'b0;
                                init_last_resp_q   <= 2'b00;
                                init_cmd_retries_q <= 8'd0;
                                init_st_q          <= INIT_IDLE;
                            end else if (init_err_loc_axi_q || (m_axi_rresp != 2'b00)) begin
                                init_elapsed_cyc_q <= ui_cyc_q - init_start_cyc_q;
                                init_st_q          <= INIT_IDLE;
                            end else begin
                                init_st_q <= INIT_REQ_TX;
                            end
                        end else begin
                            init_idx_q <= init_idx_q + 8'd1;
                        end
                    end
                end

                INIT_REQ_TX: begin
                    if (init_abort_pend_q || axil_rem_abort_q) begin
                        init_abort_pend_q  <= 1'b0;
                        init_done_q        <= 1'b0;
                        init_err_timeout_q <= 1'b0;
                        init_err_loc_axi_q <= 1'b0;
                        init_err_rem_axi_q <= 1'b0;
                        init_err_align_q   <= 1'b0;
                        init_last_resp_q   <= 2'b00;
                        init_cmd_retries_q <= 8'd0;
                        init_st_q          <= INIT_IDLE;
                    end else if (fifo_rst_ui || !rx_stat_ui.ch_up) begin
                        init_err_timeout_q <= 1'b1;
                        init_elapsed_cyc_q <= ui_cyc_q - init_start_cyc_q;
                        init_st_q          <= INIT_IDLE;
                    end else if (txp_grant_init) begin
                        init_st_q <= INIT_WAIT_TX;
                    end
                end

                INIT_WAIT_TX: begin
                    if (fifo_rst_ui) begin
                        // txp_st_q resets synchronously on fifo_rst_ui, so init_buf is no longer read.
                        if (init_abort_pend_q || axil_rem_abort_q) begin
                            init_abort_pend_q  <= 1'b0;
                            init_done_q        <= 1'b0;
                            init_err_timeout_q <= 1'b0;
                            init_err_loc_axi_q <= 1'b0;
                            init_err_rem_axi_q <= 1'b0;
                            init_err_align_q   <= 1'b0;
                            init_last_resp_q   <= 2'b00;
                            init_cmd_retries_q <= 8'd0;
                        end else begin
                            init_err_timeout_q <= 1'b1;
                            init_elapsed_cyc_q <= ui_cyc_q - init_start_cyc_q;
                        end
                        init_st_q <= INIT_IDLE;
                    end else if (txp_init_done_p) begin
                        if (init_abort_pend_q || axil_rem_abort_q) begin
                            init_abort_pend_q  <= 1'b0;
                            init_done_q        <= 1'b0;
                            init_err_timeout_q <= 1'b0;
                            init_err_loc_axi_q <= 1'b0;
                            init_err_rem_axi_q <= 1'b0;
                            init_err_align_q   <= 1'b0;
                            init_last_resp_q   <= 2'b00;
                            init_cmd_retries_q <= 8'd0;
                            init_st_q          <= INIT_IDLE;
                        end else if (!rx_stat_ui.ch_up) begin
                            init_err_timeout_q <= 1'b1;
                            init_elapsed_cyc_q <= ui_cyc_q - init_start_cyc_q;
                            init_st_q          <= INIT_IDLE;
                        end else begin
                            init_retry_timer_q <= 16'(REM_RETRY_CYCLES);
                            init_st_q          <= INIT_WAIT_RESP;
                        end
                    end
                end

                INIT_WAIT_RESP: begin
                    if (fifo_rst_ui || !rx_stat_ui.ch_up) begin
                        init_err_timeout_q <= 1'b1;
                        init_elapsed_cyc_q <= ui_cyc_q - init_start_cyc_q;
                        init_st_q          <= INIT_IDLE;
                    end else if (rxp_deliver_resp_p) begin
                        logic [1:0] rcode;
                        rcode            = rxp_arg0_q[1:0];
                        init_last_resp_q <= rcode;
                        if (rcode != 2'b00) begin
                            init_err_rem_axi_q <= 1'b1;
                            init_elapsed_cyc_q <= ui_cyc_q - init_start_cyc_q;
                            init_st_q          <= INIT_IDLE;
                        end else if (init_op_q == REM_OP_AXI_WRITE) begin
                            if (init_beats_left_q <= {12'd0, init_chunk_beats_q}) begin
                                init_beats_left_q  <= 20'd0;
                                init_done_q        <= 1'b1;
                                init_elapsed_cyc_q <= ui_cyc_q - init_start_cyc_q;
                                init_st_q          <= INIT_IDLE;
                            end else begin
                                init_cur_loc_q    <= init_cur_loc_q + {19'd0, init_chunk_beats_q, 5'd0};
                                init_cur_rem_q    <= init_cur_rem_q + {19'd0, init_chunk_beats_q, 5'd0};
                                init_beats_left_q <= init_beats_left_q - {12'd0, init_chunk_beats_q};
                                init_st_q         <= INIT_PREP_CHUNK;
                            end
                        end else if (init_op_q == REM_OP_AXI_READ) begin
                            init_idx_q <= 8'd0;
                            init_st_q  <= INIT_LOC_WR_AW;
                        end else begin
                            if (init_op_q == REM_OP_AXIL_READ) begin
                                reg_rem_axil_rdata_q <= rxp_arg1_q;
                            end
                            init_done_q        <= 1'b1;
                            init_elapsed_cyc_q <= ui_cyc_q - init_start_cyc_q;
                            init_st_q          <= INIT_IDLE;
                        end
                    end else if (!((rxp_st_q != RXP_WAIT_SOP) && rxp_rem_resp_accept_q)) begin
                        if (init_retry_timer_q == 16'd0) begin
                            if (init_cmd_retries_q >= 8'(REM_MAX_RETRIES)) begin
                                init_err_timeout_q <= 1'b1;
                                init_elapsed_cyc_q <= ui_cyc_q - init_start_cyc_q;
                                init_st_q          <= INIT_IDLE;
                            end else begin
                                init_cmd_retries_q <= init_cmd_retries_q + 8'd1;
                                if (init_tot_retries_q != 16'hFFFF) begin
                                    init_tot_retries_q <= init_tot_retries_q + 16'd1;
                                end
                                init_st_q <= INIT_REQ_TX;
                            end
                        end else begin
                            init_retry_timer_q <= init_retry_timer_q - 16'd1;
                        end
                    end
                end

                INIT_LOC_WR_AW: begin
                    if (maxi_busy_q && !maxi_owner_q && m_axi_awready) begin
                        init_idx_q <= 8'd0;
                        init_st_q  <= INIT_LOC_WR_W;
                    end
                end

                INIT_LOC_WR_W: begin
                    if (maxi_busy_q && !maxi_owner_q && m_axi_wready) begin
                        if (init_idx_q + 8'd1 >= init_chunk_beats_q) begin
                            init_st_q <= INIT_LOC_WR_B;
                        end else begin
                            init_idx_q <= init_idx_q + 8'd1;
                        end
                    end
                end

                INIT_LOC_WR_B: begin
                    if (maxi_busy_q && !maxi_owner_q && m_axi_bvalid) begin
                        maxi_busy_q <= 1'b0;
                        if (init_abort_pend_q || axil_rem_abort_q) begin
                            init_abort_pend_q  <= 1'b0;
                            init_done_q        <= 1'b0;
                            init_err_timeout_q <= 1'b0;
                            init_err_loc_axi_q <= 1'b0;
                            init_err_rem_axi_q <= 1'b0;
                            init_err_align_q   <= 1'b0;
                            init_last_resp_q   <= 2'b00;
                            init_cmd_retries_q <= 8'd0;
                            init_st_q          <= INIT_IDLE;
                        end else if (m_axi_bresp != 2'b00) begin
                            init_err_loc_axi_q <= 1'b1;
                            init_last_resp_q   <= m_axi_bresp;
                            init_elapsed_cyc_q <= ui_cyc_q - init_start_cyc_q;
                            init_st_q          <= INIT_IDLE;
                        end else if (init_beats_left_q <= {12'd0, init_chunk_beats_q}) begin
                            init_beats_left_q  <= 20'd0;
                            init_done_q        <= 1'b1;
                            init_elapsed_cyc_q <= ui_cyc_q - init_start_cyc_q;
                            init_st_q          <= INIT_IDLE;
                        end else begin
                            init_cur_loc_q    <= init_cur_loc_q + {19'd0, init_chunk_beats_q, 5'd0};
                            init_cur_rem_q    <= init_cur_rem_q + {19'd0, init_chunk_beats_q, 5'd0};
                            init_beats_left_q <= init_beats_left_q - {12'd0, init_chunk_beats_q};
                            init_st_q         <= INIT_PREP_CHUNK;
                        end
                    end
                end

                default: init_st_q <= INIT_IDLE;
            endcase

            // ---------------- Responder FSM ----------------
            case (resp_st_q)
                RESP_IDLE: begin
                    if (rxp_deliver_req_p) begin
                        resp_req_type_q <= rxp_type_q;
                        resp_req_id_q   <= rxp_seq_q;
                        resp_req_cnt_q  <= resp_req_cnt_q + 32'd1;
                        resp_idx_q      <= 8'd0;
                        resp_code_q     <= 2'b00;
                        resp_rdata_q    <= 32'd0;

                        if (rxp_type_q == PKT_REM_AXI_WR_REQ) begin
                            last_axil_wr_valid_q <= 1'b0;
                            resp_addr_q          <= rxp_arg0_q;
                            resp_beats_q         <= rxp_beats_q[7:0];
                            if (valid_axi_chunk(rxp_arg0_q, rxp_beats_q)) begin
                                resp_st_q <= RESP_AXI_WR_AW;
                            end else begin
                                resp_code_q <= 2'b11;
                                resp_st_q   <= RESP_REQ_TX;
                            end
                        end else if (rxp_type_q == PKT_REM_AXI_RD_REQ) begin
                            last_axil_wr_valid_q <= 1'b0;
                            resp_addr_q          <= rxp_arg0_q;
                            resp_beats_q         <= rxp_arg1_q[7:0];
                            if (valid_axi_chunk(rxp_arg0_q, rxp_arg1_q[15:0])) begin
                                resp_st_q <= RESP_AXI_RD_AR;
                            end else begin
                                resp_beats_q <= 8'd1;
                                resp_code_q  <= 2'b11;
                                resp_st_q    <= RESP_REQ_TX;
                            end
                        end else if (rxp_type_q == PKT_REM_AXIL_REQ) begin
                            logic        is_wr;
                            logic [15:0] laddr;
                            is_wr        = rxp_arg0_q[31];
                            laddr        = rxp_arg0_q[15:0];
                            resp_addr_q  <= {16'd0, laddr};
                            resp_wdata_q <= rxp_arg1_q;
                            resp_beats_q <= 8'd1;
                            if (!is_wr) begin
                                last_axil_wr_valid_q <= 1'b0;
                            end

                            if (laddr[1:0] != 2'b00) begin
                                resp_code_q  <= 2'b11;
                                resp_rdata_q <= 32'hDEAD_C0DE;
                                resp_st_q    <= RESP_REQ_TX;
                            end else if (is_wr && last_axil_wr_valid_q && (rxp_seq_q == last_axil_wr_id_q)) begin
                                resp_code_q  <= last_axil_wr_resp_q;
                                resp_rdata_q <= 32'd0;
                                resp_st_q    <= RESP_REQ_TX;
                            end else if (laddr[15:12] == 4'h5) begin
                                // Internal Card #2 fwe_qsfp_0 CSR space (0x5000..0x53FF)
                                if (!is_wr) begin
                                    resp_code_q <= 2'b00;
                                    if (laddr[11:10] != 2'b00) begin
                                        resp_rdata_q <= 32'hDEAD_C0DE;
                                    end else begin
                                        case (laddr[9:2])
                                            8'h00: resp_rdata_q <= CORE_ID_MAGIC;
                                            8'h01: resp_rdata_q <= eff_ctrl_ui;
                                            8'h02: resp_rdata_q <= reg_link_status_ui;
                                            8'h03: resp_rdata_q <= {15'd0, rx_stat_ui.rem_rx_rdy, local_mig_stat_ui};
                                            8'h04: resp_rdata_q <= reg_lane_map_ui;
                                            8'h05: resp_rdata_q <= reg_err_cnts_ui;
                                            8'h06: resp_rdata_q <= tx_pkt_cnt_q;
                                            8'h07: resp_rdata_q <= rx_pkt_ok_cnt_q;
                                            8'h0A: resp_rdata_q <= reg_bench_stat_ui;
                                            8'h0E: resp_rdata_q <= reg_gpio_in_ui;
                                            8'h0F: resp_rdata_q <= ui_cyc_q;
                                            8'h10: resp_rdata_q <= reg_icap_wbstar_ui_q;
                                            8'h11: resp_rdata_q <= {31'd0, icap_unlocked_ui_q};
                                            8'h12: resp_rdata_q <= {icap_stat_ui.rem_hi16, icap_cmd_delay_ui_q};
                                            8'h13: resp_rdata_q <= reg_icap_status_ui;
                                            8'h14: resp_rdata_q <= icap_stat_ui.bootsts;
                                            8'h16: resp_rdata_q <= REM_BRIDGE_CAP_MAGIC;
                                            8'h1D: resp_rdata_q <= reg_rem_status_ui;
                                            8'h1F: resp_rdata_q <= resp_req_cnt_q + 32'd1;
                                            default: resp_rdata_q <= 32'hDEAD_C0DE;
                                        endcase
                                    end
                                end else begin
                                    logic valid_rem_icap_reg;
                                    valid_rem_icap_reg = (laddr[11:10] == 2'b00) &&
                                                         (laddr[9:2] == 8'h10 || laddr[9:2] == 8'h11 || laddr[9:2] == 8'h12);
                                    if (laddr[11:10] == 2'b00 && laddr[9:2] == 8'h10) begin
                                        rem_icap_wr_wbstar_p <= 1'b1;
                                        rem_icap_wbstar_val  <= rxp_arg1_q;
                                        resp_code_q          <= 2'b00;
                                    end else if (laddr[11:10] == 2'b00 && laddr[9:2] == 8'h11) begin
                                        rem_icap_wr_unlock_p <= 1'b1;
                                        rem_icap_unlock_val  <= rxp_arg1_q;
                                        resp_code_q          <= 2'b00;
                                    end else if (laddr[11:10] == 2'b00 && laddr[9:2] == 8'h12) begin
                                        rem_icap_wr_ctrl_p   <= 1'b1;
                                        rem_icap_ctrl_val    <= rxp_arg1_q;
                                        resp_code_q          <= 2'b00;
                                    end else begin
                                        resp_code_q <= 2'b10;
                                    end
                                    last_axil_wr_valid_q <= 1'b1;
                                    last_axil_wr_id_q    <= rxp_seq_q;
                                    last_axil_wr_resp_q  <= valid_rem_icap_reg ? 2'b00 : 2'b10;
                                end
                                resp_st_q <= RESP_REQ_TX;
                            end else if (laddr[15:13] == 3'b011) begin
                                // External Card #2 fwe_0 CSR space (0x6000..0x7FFF) via m_axil
                                if (is_wr) begin
                                    m_axil_awaddr  <= {16'd0, laddr};
                                    m_axil_awvalid <= 1'b1;
                                    m_axil_wdata   <= rxp_arg1_q;
                                    m_axil_wvalid  <= 1'b1;
                                    m_axil_bready  <= 1'b1;
                                    resp_st_q      <= RESP_AXIL_WR;
                                end else begin
                                    m_axil_araddr  <= {16'd0, laddr};
                                    m_axil_arvalid <= 1'b1;
                                    m_axil_rready  <= 1'b1;
                                    resp_st_q      <= RESP_AXIL_RD;
                                end
                            end else begin
                                resp_code_q  <= 2'b11;
                                resp_rdata_q <= 32'hDEAD_C0DE;
                                resp_st_q    <= RESP_REQ_TX;
                            end
                        end
                    end
                end

                RESP_AXI_WR_AW: begin
                    if (maxi_busy_q && maxi_owner_q && m_axi_awready) begin
                        resp_idx_q <= 8'd0;
                        resp_st_q  <= RESP_AXI_WR_W;
                    end
                end

                RESP_AXI_WR_W: begin
                    if (maxi_busy_q && maxi_owner_q && m_axi_wready) begin
                        if (resp_idx_q + 8'd1 >= resp_beats_q) begin
                            resp_st_q <= RESP_AXI_WR_B;
                        end else begin
                            resp_idx_q <= resp_idx_q + 8'd1;
                        end
                    end
                end

                RESP_AXI_WR_B: begin
                    if (maxi_busy_q && maxi_owner_q && m_axi_bvalid) begin
                        maxi_busy_q <= 1'b0;
                        resp_code_q <= m_axi_bresp;
                        resp_st_q   <= RESP_REQ_TX;
                    end
                end

                RESP_AXI_RD_AR: begin
                    if (maxi_busy_q && maxi_owner_q && m_axi_arready) begin
                        resp_idx_q <= 8'd0;
                        resp_st_q  <= RESP_AXI_RD_R;
                    end
                end

                RESP_AXI_RD_R: begin
                    if (maxi_busy_q && maxi_owner_q && m_axi_rvalid) begin
                        if (m_axi_rresp != 2'b00) begin
                            resp_code_q <= m_axi_rresp;
                        end
                        if (m_axi_rlast || (resp_idx_q + 8'd1 == resp_beats_q)) begin
                            maxi_busy_q <= 1'b0;
                            resp_st_q   <= RESP_REQ_TX;
                        end else begin
                            resp_idx_q <= resp_idx_q + 8'd1;
                        end
                    end
                end

                RESP_AXIL_WR: begin
                    if (m_axil_awvalid && m_axil_awready) begin
                        m_axil_awvalid <= 1'b0;
                    end
                    if (m_axil_wvalid && m_axil_wready) begin
                        m_axil_wvalid <= 1'b0;
                    end
                    if (m_axil_bvalid && m_axil_bready) begin
                        m_axil_awvalid       <= 1'b0;
                        m_axil_wvalid        <= 1'b0;
                        m_axil_bready        <= 1'b0;
                        resp_code_q          <= m_axil_bresp;
                        last_axil_wr_valid_q <= 1'b1;
                        last_axil_wr_id_q    <= resp_req_id_q;
                        last_axil_wr_resp_q  <= m_axil_bresp;
                        resp_st_q            <= RESP_REQ_TX;
                    end
                end

                RESP_AXIL_RD: begin
                    if (m_axil_arvalid && m_axil_arready) begin
                        m_axil_arvalid <= 1'b0;
                    end
                    if (m_axil_rvalid && m_axil_rready) begin
                        m_axil_arvalid <= 1'b0;
                        m_axil_rready  <= 1'b0;
                        resp_code_q    <= m_axil_rresp;
                        resp_rdata_q   <= m_axil_rdata;
                        resp_st_q      <= RESP_REQ_TX;
                    end
                end

                RESP_REQ_TX: begin
                    if (fifo_rst_ui || !rx_stat_ui.ch_up) begin
                        resp_st_q <= RESP_IDLE;
                    end else if (txp_grant_resp) begin
                        resp_st_q <= RESP_WAIT_TX;
                    end
                end

                RESP_WAIT_TX: begin
                    // Wait until txp finishes reading resp_buf (or fifo_rst_ui resets txp_st_q)
                    if (fifo_rst_ui || txp_resp_done_p) begin
                        resp_st_q <= RESP_IDLE;
                    end
                end

                default: resp_st_q <= RESP_IDLE;
            endcase
        end
    end

    // -------------------------------------------------------------------------
    // 9. BAR0 + 0x5000 AXI4-Lite Slave (ui_clk = 333.25 MHz)
    // -------------------------------------------------------------------------
    assign reg_link_status_ui = {
        mig_tap_ok_ui,
        fr_stat_ui.gpio_pins[4], // mod_sel_l
        fr_stat_ui.gpio_pins[3], // reset_l
        fr_stat_ui.gpio_pins[2], // lp_mode
        fr_stat_ui.gpio_pins[1], // interrupt_l
        fr_stat_ui.gpio_pins[0], // mod_prsn_l
        rx_stat_ui.rem_ln_up,
        rx_stat_ui.rem_ch_up,
        rx_stat_ui.ch_up,
        rx_stat_ui.ln_up,
        rx_stat_ui.blk_lock,
        fr_stat_ui.gt_stat       // {rxcdrlock[3:0], gtpowergood[3:0], rx_cdr_stable, rx_reset_done, tx_reset_done, qpll0lock}
    };

    assign reg_lane_map_ui = {
        rx_stat_ui.rem_mig,
        rx_stat_ui.dsk_spread,
        rx_stat_ui.auto_pol,
        rx_stat_ui.phys_lids
    };

    assign reg_err_cnts_ui = {
        rx_stat_ui.hard_err,
        rx_stat_ui.soft_err,
        crc_err_cnt_q
    };

    assign reg_bench_stat_ui = {
        last_rtt_cyc_q,
        payload_err_cnt_q,
        bench_done_q,
        bench_busy_q
    };

    assign reg_gpio_in_ui = {25'd0, fr_stat_ui.gpio_pins};
    assign reg_icap_status_ui = {
        icap_stat_ui.bootsts[15:0],
        9'd0,
        icap_stat_ui.fired,
        icap_stat_ui.armed | (icap_arm_hold_ui_q != 4'd0),
        icap_unlocked_ui_q,
        icap_stat_ui.bootsts_valid,
        icap_stat_ui.prerror,
        icap_stat_ui.prdone,
        icap_stat_ui.avail
    };

    wire rem_busy_ui = (init_st_q != INIT_IDLE) || axil_rem_start_q || init_abort_pend_q || tx_init_active;
    assign reg_rem_status_ui = {
        init_tot_retries_q,
        init_cmd_retries_q,
        init_last_resp_q,
        init_err_align_q,
        init_err_rem_axi_q,
        init_err_loc_axi_q,
        init_err_timeout_q,
        init_done_q,
        rem_busy_ui
    };

    logic         aw_lat_q  = 1'b0;
    logic [11:0]  aw_addr_q = 12'd0;
    logic         w_lat_q   = 1'b0;
    logic [31:0]  w_data_q  = 32'd0;
    logic [31:0]  utx_stg_q [0:7];
    logic [259:0] urx_lat_q = 260'd0;

    always_ff @(posedge clk) begin
        if (!aresetn) begin
            s_axil_awready       <= 1'b0;
            s_axil_wready        <= 1'b0;
            s_axil_bvalid        <= 1'b0;
            s_axil_bresp         <= 2'b00;
            s_axil_arready       <= 1'b0;
            s_axil_rvalid        <= 1'b0;
            s_axil_rresp         <= 2'b00;
            s_axil_rdata         <= 32'd0;
            aw_lat_q             <= 1'b0;
            w_lat_q              <= 1'b0;
            reg_ctrl_ui_q        <= 32'h0002_0005;
            reg_icap_wbstar_ui_q <= 32'h0000_0000;
            icap_unlocked_ui_q   <= 1'b0;
            icap_arm_hold_ui_q   <= 4'd0;
            axil_bench_start_q   <= 1'b0;
            axil_utx_send_q      <= 1'b0;
            axil_rem_start_q     <= 1'b0;
            axil_rem_op_q        <= REM_OP_NONE;
            axil_rem_abort_q     <= 1'b0;
            reg_rem_loc_addr_q   <= 32'd0;
            reg_rem_rem_addr_q   <= 32'd0;
            reg_rem_byte_len_q   <= 32'd0;
            reg_rem_axil_wdata_q <= 32'd0;
            utx_wr_en            <= 1'b0;
            urx_rd_en            <= 1'b0;
        end else begin
            s_axil_awready     <= 1'b0;
            s_axil_wready      <= 1'b0;
            s_axil_arready     <= 1'b0;
            axil_bench_start_q <= 1'b0;
            axil_utx_send_q    <= 1'b0;
            axil_rem_start_q   <= 1'b0;
            axil_rem_abort_q   <= 1'b0;
            utx_wr_en          <= 1'b0;
            urx_rd_en          <= 1'b0;

            if (icap_arm_hold_ui_q != 4'd0) begin
                icap_arm_hold_ui_q <= icap_arm_hold_ui_q - 4'd1;
                if (icap_arm_hold_ui_q == 4'd1) begin
                    icap_arm_tog_ui_q <= ~icap_arm_tog_ui_q;
                end
            end

            // Remote ICAPE3 writes forwarded from Responder FSM (Card #2 over 100G fiber)
            if (rem_icap_wr_wbstar_p) begin
                reg_icap_wbstar_ui_q <= rem_icap_wbstar_val;
            end
            if (rem_icap_wr_unlock_p) begin
                icap_unlocked_ui_q <= (rem_icap_unlock_val == ICAP_UNLOCK_MAGIC);
            end
            if (rem_icap_wr_ctrl_p) begin
                icap_unlocked_ui_q <= 1'b0;
                if (rem_icap_ctrl_val == 32'h0000_0000 || rem_icap_ctrl_val[31:16] == 16'h434E) begin
                    icap_arm_hold_ui_q   <= 4'd0;
                    icap_cancel_tog_ui_q <= ~icap_cancel_tog_ui_q;
                end else if (icap_unlocked_ui_q && rem_icap_ctrl_val[31:16] == ICAP_GO_MAGIC && icap_arm_hold_ui_q == 4'd0) begin
                    icap_cmd_wbstar_ui_q <= reg_icap_wbstar_ui_q;
                    icap_cmd_delay_ui_q  <= rem_icap_ctrl_val[15:0];
                    icap_arm_hold_ui_q   <= 4'd12;
                end
            end

            if (s_axil_awvalid && !aw_lat_q && !s_axil_bvalid) begin
                s_axil_awready <= 1'b1;
                aw_lat_q       <= 1'b1;
                aw_addr_q      <= s_axil_awaddr;
            end
            if (s_axil_wvalid && !w_lat_q && !s_axil_bvalid) begin
                s_axil_wready <= 1'b1;
                w_lat_q       <= 1'b1;
                w_data_q      <= s_axil_wdata;
            end

            if (aw_lat_q && w_lat_q) begin
                aw_lat_q      <= 1'b0;
                w_lat_q       <= 1'b0;
                s_axil_bvalid <= 1'b1;
                s_axil_bresp  <= 2'b00;
                case (aw_addr_q[9:2])
                    8'h01: reg_ctrl_ui_q <= w_data_q;
                    8'h08: begin
                        bench_beats_q      <= w_data_q[15:0];
                        bench_mode_q       <= w_data_q[23:16];
                        axil_bench_start_q <= w_data_q[31];
                    end
                    8'h09: bench_total_pkts_q <= w_data_q;
                    8'h0D: begin
                        // Direct bit-bang write convenience alias for GPIO pins:
                        // [0]=modsel_low, [1]=reset_low, [2]=lpmode_low, [4]=scl_low, [5]=sda_low
                        reg_ctrl_ui_q[2:0]   <= w_data_q[2:0];
                        reg_ctrl_ui_q[21:20] <= w_data_q[5:4];
                    end
                    8'h10: reg_icap_wbstar_ui_q <= w_data_q;
                    8'h11: icap_unlocked_ui_q   <= (w_data_q == ICAP_UNLOCK_MAGIC);
                    8'h12: begin
                        icap_unlocked_ui_q <= 1'b0;
                        if (w_data_q == 32'h0000_0000 || w_data_q[31:16] == 16'h434E) begin
                            icap_arm_hold_ui_q    <= 4'd0;
                            icap_cancel_tog_ui_q  <= ~icap_cancel_tog_ui_q;
                        end else if (icap_unlocked_ui_q && w_data_q[31:16] == ICAP_GO_MAGIC && icap_arm_hold_ui_q == 4'd0) begin
                            icap_cmd_wbstar_ui_q <= reg_icap_wbstar_ui_q;
                            icap_cmd_delay_ui_q  <= w_data_q[15:0];
                            icap_arm_hold_ui_q   <= 4'd12;
                        end
                    end
                    8'h17: if (!rem_busy_ui) reg_rem_loc_addr_q   <= w_data_q;
                    8'h18: if (!rem_busy_ui) reg_rem_rem_addr_q   <= w_data_q;
                    8'h19: if (!rem_busy_ui) reg_rem_byte_len_q   <= w_data_q;
                    8'h1A: if (!rem_busy_ui) reg_rem_axil_wdata_q <= w_data_q;
                    8'h1C: begin
                        if (w_data_q[2:0] == REM_OP_ABORT_CLR) begin
                            axil_rem_abort_q <= 1'b1;
                        end else if (w_data_q[31] && !rem_busy_ui) begin
                            axil_rem_op_q    <= w_data_q[2:0];
                            axil_rem_start_q <= 1'b1;
                        end
                    end
                    8'h20, 8'h21, 8'h22, 8'h23, 8'h24, 8'h25, 8'h26, 8'h27: begin
                        utx_stg_q[aw_addr_q[4:2]] <= w_data_q;
                    end
                    8'h28: begin
                        if (w_data_q[0] && !utx_full) begin
                            utx_wr_en <= 1'b1;
                            utx_din   <= {w_data_q[1], 3'b000,
                                          utx_stg_q[7], utx_stg_q[6], utx_stg_q[5], utx_stg_q[4],
                                          utx_stg_q[3], utx_stg_q[2], utx_stg_q[1], utx_stg_q[0]};
                        end
                        if (w_data_q[2]) begin
                            axil_utx_beats_q <= w_data_q[31:16];
                            axil_utx_send_q  <= 1'b1;
                        end
                    end
                    8'h29: axil_utx_arg0_q <= w_data_q;
                    8'h38: begin
                        if (w_data_q[0] && !urx_empty) begin
                            urx_lat_q <= urx_dout;
                            urx_rd_en <= 1'b1;
                        end
                    end
                    default: ;
                endcase
            end else if (s_axil_bvalid && s_axil_bready) begin
                s_axil_bvalid <= 1'b0;
            end

            if (s_axil_arvalid && !s_axil_rvalid) begin
                s_axil_arready <= 1'b1;
                s_axil_rvalid  <= 1'b1;
                s_axil_rresp   <= 2'b00;
                case (s_axil_araddr[9:2])
                    8'h00: s_axil_rdata <= CORE_ID_MAGIC;
                    8'h01: s_axil_rdata <= eff_ctrl_ui;
                    8'h02: s_axil_rdata <= reg_link_status_ui;
                    8'h03: s_axil_rdata <= {15'd0, rx_stat_ui.rem_rx_rdy, local_mig_stat_ui};
                    8'h04: s_axil_rdata <= reg_lane_map_ui;
                    8'h05: s_axil_rdata <= reg_err_cnts_ui;
                    8'h06: s_axil_rdata <= tx_pkt_cnt_q;
                    8'h07: s_axil_rdata <= rx_pkt_ok_cnt_q;
                    8'h08: s_axil_rdata <= {8'd0, bench_mode_q, bench_beats_q};
                    8'h09: s_axil_rdata <= bench_total_pkts_q;
                    8'h0A: s_axil_rdata <= reg_bench_stat_ui;
                    8'h0B: s_axil_rdata <= bench_elapsed_cyc_q;
                    8'h0C: s_axil_rdata <= pong_rx_cnt_q;
                    8'h0D: s_axil_rdata <= {26'd0, eff_ctrl_ui[21:20], 1'b0, eff_ctrl_ui[2:0]};
                    8'h0E: s_axil_rdata <= reg_gpio_in_ui;
                    8'h0F: s_axil_rdata <= ui_cyc_q;
                    8'h10: s_axil_rdata <= reg_icap_wbstar_ui_q;
                    8'h11: s_axil_rdata <= {31'd0, icap_unlocked_ui_q};
                    8'h12: s_axil_rdata <= {icap_stat_ui.rem_hi16, icap_cmd_delay_ui_q};
                    8'h13: s_axil_rdata <= reg_icap_status_ui;
                    8'h14: s_axil_rdata <= icap_stat_ui.bootsts;
                    8'h16: s_axil_rdata <= REM_BRIDGE_CAP_MAGIC;
                    8'h17: s_axil_rdata <= reg_rem_loc_addr_q;
                    8'h18: s_axil_rdata <= reg_rem_rem_addr_q;
                    8'h19: s_axil_rdata <= reg_rem_byte_len_q;
                    8'h1A: s_axil_rdata <= reg_rem_axil_wdata_q;
                    8'h1B: s_axil_rdata <= reg_rem_axil_rdata_q;
                    8'h1C: s_axil_rdata <= {29'd0, init_op_q};
                    8'h1D: s_axil_rdata <= reg_rem_status_ui;
                    8'h1E: s_axil_rdata <= init_elapsed_cyc_q;
                    8'h1F: s_axil_rdata <= resp_req_cnt_q;
                    8'h28: s_axil_rdata <= {6'd0, utx_cnt, 14'd0, utx_full, utx_empty};
                    8'h30, 8'h31, 8'h32, 8'h33, 8'h34, 8'h35, 8'h36, 8'h37: begin
                        s_axil_rdata <= urx_lat_q[s_axil_araddr[4:2]*32 +: 32];
                    end
                    8'h38: s_axil_rdata <= {urx_lat_q[259], 5'd0, urx_cnt, 14'd0, urx_full, urx_empty};
                    default: s_axil_rdata <= 32'hDEAD_C0DE;
                endcase
            end else if (s_axil_rvalid && s_axil_rready) begin
                s_axil_rvalid <= 1'b0;
            end
        end
    end

    // -------------------------------------------------------------------------
    // 10. JTAG VIO Bridge Exports (freerun_clk = 78.125 MHz for Card #2)
    //     Note: probe_in3 reads live gpio_sync_fr_q directly in freerun_clk for instant JTAG I2C bit-bang!
    // -------------------------------------------------------------------------
    vio_telem_t vio_in_ui, vio_in_fr;
    assign vio_in_ui = '{
        link_status: reg_link_status_ui,
        mig_and_map: {local_mig_stat_ui, reg_lane_map_ui[15:0]},
        err_cnts:    reg_err_cnts_ui,
        gpio_in:     32'd0,
        tx_pkt_cnt:  tx_pkt_cnt_q,
        pong_cnt:    pong_rx_cnt_q,
        bench_cyc:   bench_elapsed_cyc_q,
        ui_cyc:      ui_cyc_q,
        bench_stat:  reg_bench_stat_ui,
        rx_ok_cnt:   rx_pkt_ok_cnt_q
    };

    xpm_cdc_array_single #(
        .DEST_SYNC_FF   (3),
        .INIT_SYNC_FF   (1),
        .SIM_ASSERT_CHK (0),
        .SRC_INPUT_REG  (0),
        .WIDTH          ($bits(vio_telem_t))
    ) u_cdc_vio_ui2fr (
        .src_clk  (clk),
        .src_in   (vio_in_ui),
        .dest_clk (freerun_clk),
        .dest_out (vio_in_fr)
    );

    assign vio_probe_in0 = vio_in_fr.link_status;
    assign vio_probe_in1 = vio_in_fr.mig_and_map;
    assign vio_probe_in2 = vio_in_fr.err_cnts;
    assign vio_probe_in3 = {bootsts_fr_q[15:0], 2'b00, icap_fired_fr_q, icap_armed_fr,
                            bootsts_valid_fr_q, icap_prerror_fr, icap_prdone_fr, icap_avail_fr,
                            1'b0, gpio_sync_fr_q};
    assign vio_probe_in4 = vio_in_fr.tx_pkt_cnt;
    assign vio_probe_in5 = vio_in_fr.pong_cnt;
    assign vio_probe_in6 = vio_in_fr.bench_cyc;
    assign vio_probe_in7 = vio_in_fr.ui_cyc;
    assign vio_probe_in8 = vio_in_fr.bench_stat;
    assign vio_probe_in9 = vio_in_fr.rx_ok_cnt;

endmodule
