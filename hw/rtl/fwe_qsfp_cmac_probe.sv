// SPDX-License-Identifier: GPL-3.0-or-later
// 100G QSFP28 GTY Quad 227 (4 x 25.78125 Gbps = 103.125 Gbps @ 156.25 MHz K7/K6)
// + CMACE4_X0Y0 (hard 100G MAC + PCS + IEEE 802.3bj Clause 91 RS-FEC)
// + hardware PRBS-31 BER tester + open-drain SFF-8636 I2C/GPIO verification probe
// for XCKU5P_SINGLE_QSFP (100% Vivado Basic license compatible: gtwizard_ultrascale + CMACE4 Unisim).

`timescale 1ns / 1ps

module fwe_qsfp_cmac_probe (
    input  wire       sys_clk_p,
    input  wire       sys_clk_n,
    input  wire       qsfp_refclk_p,
    input  wire       qsfp_refclk_n,
    input  wire [3:0] gt_rxp_in,
    input  wire [3:0] gt_rxn_in,
    output wire [3:0] gt_txp_out,
    output wire [3:0] gt_txn_out,
    inout  wire       qsfp_scl_io,
    inout  wire       qsfp_sda_io,
    inout  wire       qsfp_mod_sel_l_io,
    inout  wire       qsfp_reset_l_io,
    inout  wire       qsfp_lp_mode_io,
    input  wire       qsfp_interrupt_l,
    input  wire       qsfp_mod_prsn_l
);

    wire sys_clk_ibuf;
    wire sys_clk;

    IBUFDS u_sys_clk_ibufds (
        .I  (sys_clk_p),
        .IB (sys_clk_n),
        .O  (sys_clk_ibuf)
    );

    BUFGCE #(
        .CE_TYPE ("ASYNC")
    ) u_sys_clk_bufg (
        .I  (sys_clk_ibuf),
        .CE (1'b1),
        .O  (sys_clk)
    );

    wire qsfp_gtrefclk00;
    IBUFDS_GTE4 #(
        .REFCLK_EN_TX_PATH  (1'b0),
        .REFCLK_HROW_CK_SEL (2'b00),
        .REFCLK_ICNTL_RX    (2'b00)
    ) u_qsfp_refclk_buf (
        .I     (qsfp_refclk_p),
        .IB    (qsfp_refclk_n),
        .CEB   (1'b0),
        .O     (qsfp_gtrefclk00),
        .ODIV2 ()
    );

    // VIO control:
    //   vio_ctrl[0]  = pull_mod_sel_low (J9)
    //   vio_ctrl[1]  = pull_reset_low   (A10)
    //   vio_ctrl[2]  = pull_lpmode_low  (E11)
    //   vio_ctrl[3]  = pull_scl_low     (A9)
    //   vio_ctrl[4]  = pull_sda_low     (H9)
    //   vio_ctrl[8]  = gt_soft_reset
    //   vio_ctrl[9]  = pma_near_end_loopback (12'b010_010_010_010)
    //   vio_ctrl[10] = prbs_cnt_reset
    //   vio_ctrl[11] = prbs31_enable (1 -> hardware PRBS-31 4'b0101 on all 4 lanes; 0 -> CMACE4 100G RS-FEC stream)
    wire [31:0] vio_ctrl;

    wire scl_raw, sda_raw, modsel_raw, rst_raw, lpm_raw;
    IOBUF u_scl    (.I(1'b0), .O(scl_raw),    .T(~vio_ctrl[3]), .IO(qsfp_scl_io));
    IOBUF u_sda    (.I(1'b0), .O(sda_raw),    .T(~vio_ctrl[4]), .IO(qsfp_sda_io));
    IOBUF u_modsel (.I(1'b0), .O(modsel_raw), .T(~vio_ctrl[0]), .IO(qsfp_mod_sel_l_io));
    IOBUF u_reset  (.I(1'b0), .O(rst_raw),    .T(~vio_ctrl[1]), .IO(qsfp_reset_l_io));
    IOBUF u_lpmode (.I(1'b0), .O(lpm_raw),    .T(~vio_ctrl[2]), .IO(qsfp_lp_mode_io));

    (* ASYNC_REG = "TRUE" *) reg [6:0] gpio_meta_q = 7'h7F, gpio_sync_q = 7'h7F;
    always @(posedge sys_clk) begin
        gpio_meta_q <= {sda_raw, scl_raw, modsel_raw, rst_raw, lpm_raw, qsfp_interrupt_l, qsfp_mod_prsn_l};
        gpio_sync_q <= gpio_meta_q;
    end

    reg [11:0] por_cnt_q = 12'd0;
    reg        por_rst_q = 1'b1;
    always @(posedge sys_clk) begin
        if (por_cnt_q != 12'hFFF) begin
            por_cnt_q <= por_cnt_q + 12'd1;
            por_rst_q <= 1'b1;
        end else begin
            por_rst_q <= 1'b0;
        end
    end

    wire        gt_reset_all   = por_rst_q | vio_ctrl[8];
    wire [11:0] gt_loopback_in = vio_ctrl[9]  ? 12'b010_010_010_010 : 12'h000;
    wire [15:0] prbs_sel       = vio_ctrl[11] ? 16'h5555 : 16'h0000; // 4'b0101 = PRBS-31 in GTYE4

    wire        tx_usrclk2;
    wire        rx_usrclk2;
    wire        tx_active;
    wire        rx_active;
    wire        qpll0lock;
    wire        tx_reset_done;
    wire        rx_reset_done;
    wire        rx_cdr_stable;
    wire [3:0]  gtpowergood;
    wire [3:0]  rxcdrlock;
    wire [3:0]  rxpmaresetdone;
    wire [3:0]  txpmaresetdone;
    wire [3:0]  rxprbserr;

    wire [319:0] gt_tx_userdata;
    wire [319:0] gt_rx_userdata;

    gtwiz_qsfp28_0 u_gtwiz (
        .gtwiz_userclk_tx_reset_in          (~(&txpmaresetdone)),
        .gtwiz_userclk_tx_srcclk_out        (),
        .gtwiz_userclk_tx_usrclk_out        (),
        .gtwiz_userclk_tx_usrclk2_out       (tx_usrclk2),
        .gtwiz_userclk_tx_active_out        (tx_active),
        .gtwiz_userclk_rx_reset_in          (~(&rxpmaresetdone)),
        .gtwiz_userclk_rx_srcclk_out        (),
        .gtwiz_userclk_rx_usrclk_out        (),
        .gtwiz_userclk_rx_usrclk2_out       (rx_usrclk2),
        .gtwiz_userclk_rx_active_out        (rx_active),
        .gtwiz_reset_clk_freerun_in         (sys_clk),
        .gtwiz_reset_all_in                 (gt_reset_all),
        .gtwiz_reset_tx_pll_and_datapath_in (1'b0),
        .gtwiz_reset_tx_datapath_in         (1'b0),
        .gtwiz_reset_rx_pll_and_datapath_in (1'b0),
        .gtwiz_reset_rx_datapath_in         (1'b0),
        .gtwiz_reset_rx_cdr_stable_out      (rx_cdr_stable),
        .gtwiz_reset_tx_done_out            (tx_reset_done),
        .gtwiz_reset_rx_done_out            (rx_reset_done),
        .gtwiz_userdata_tx_in               (gt_tx_userdata),
        .gtwiz_userdata_rx_out              (gt_rx_userdata),
        .gtrefclk00_in                      (qsfp_gtrefclk00),
        .qpll0lock_out                      (qpll0lock),
        .qpll0outclk_out                    (),
        .qpll0outrefclk_out                 (),
        .gtyrxn_in                          (gt_rxn_in),
        .gtyrxp_in                          (gt_rxp_in),
        .loopback_in                        (gt_loopback_in),
        .rxprbscntreset_in                  ({4{vio_ctrl[10]}}),
        .rxprbssel_in                       (prbs_sel),
        .txprbssel_in                       (prbs_sel),
        .gtpowergood_out                    (gtpowergood),
        .gtytxn_out                         (gt_txn_out),
        .gtytxp_out                         (gt_txp_out),
        .rxcdrlock_out                      (rxcdrlock),
        .rxpmaresetdone_out                 (rxpmaresetdone),
        .rxprbserr_out                      (rxprbserr),
        .txpmaresetdone_out                 (txpmaresetdone)
    );

    // Direct Unisim CMACE4_X0Y0 (hard 100G MAC + PCS + IEEE 802.3bj Clause 91 RS-FEC in X3Y3)
    // Pack/unpack 80-bit CAUI-4 lanes (8 bytes + 16 alt bits -> 8 x 10-bit words per UG578)
    wire [63:0] cmac_tx_d  [0:3];
    wire [15:0] cmac_tx_ad [0:3];
    wire [63:0] cmac_rx_d  [0:3];
    wire [15:0] cmac_rx_ad [0:3];

    genvar ln, bt;
    generate
        for (ln = 0; ln < 4; ln = ln + 1) begin : g_serdes_map
            for (bt = 0; bt < 8; bt = bt + 1) begin : g_word10
                assign gt_tx_userdata[ln*80 + bt*10 +: 10] = {
                    cmac_tx_ad[ln][bt*2 + 1],
                    cmac_tx_ad[ln][bt*2],
                    cmac_tx_d[ln][bt*8 +: 8]
                };
                assign cmac_rx_d[ln][bt*8 +: 8]  = gt_rx_userdata[ln*80 + bt*10 +: 8];
                assign cmac_rx_ad[ln][bt*2]      = gt_rx_userdata[ln*80 + bt*10 + 8];
                assign cmac_rx_ad[ln][bt*2 + 1]  = gt_rx_userdata[ln*80 + bt*10 + 9];
            end
        end
    endgenerate

    wire stat_rx_aligned;
    wire stat_rx_status;
    wire stat_rx_rsfec_lane_alignment_status;
    wire stat_rx_rsfec_am_lock0, stat_rx_rsfec_am_lock1, stat_rx_rsfec_am_lock2, stat_rx_rsfec_am_lock3;
    wire tx_rdyout;

    (* LOC = "CMACE4_X0Y0" *)
    CMACE4 #(
        .CTL_PTP_TRANSPCLK_MODE ("FALSE"),
        .CTL_RX_CHECK_ACK       ("TRUE"),
        .CTL_RX_CHECK_PREAMBLE  ("FALSE"),
        .CTL_RX_CHECK_SFD       ("FALSE"),
        .CTL_RX_DELETE_FCS      ("TRUE"),
        .CTL_RX_IGNORE_FCS      ("FALSE"),
        .CTL_TX_FCS_INS_ENABLE  ("TRUE"),
        .CTL_TX_IGNORE_FCS      ("TRUE")
    ) u_cmace4 (
        .DRP_CLK                                (sys_clk),
        .DRP_ADDR                               (10'd0),
        .DRP_DI                                 (16'd0),
        .DRP_EN                                 (1'b0),
        .DRP_WE                                 (1'b0),
        .TX_CLK                                 (tx_usrclk2),
        .TX_RESET                               (~tx_reset_done),
        .RX_CLK                                 (tx_usrclk2),
        .RX_RESET                               (~rx_reset_done),
        .RX_SERDES_CLK                          ({6'd0, {4{rx_usrclk2}}}),
        .RX_SERDES_RESET                        ({6'b111111, {4{~rx_reset_done}}}),
        .CTL_CAUI4_MODE                         (1'b1),
        .CTL_TX_RSFEC_ENABLE                    (1'b1),
        .CTL_RX_RSFEC_ENABLE                    (1'b1),
        .CTL_RX_RSFEC_ENABLE_CORRECTION         (1'b1),
        .CTL_RX_RSFEC_ENABLE_INDICATION         (1'b1),
        .CTL_RSFEC_IEEE_ERROR_INDICATION_MODE   (1'b1),
        .CTL_RSFEC_ENABLE_TRANSCODER_BYPASS_MODE(1'b0),
        .CTL_TX_ENABLE                          (1'b1),
        .CTL_RX_ENABLE                          (1'b1),
        .CTL_TX_SEND_IDLE                       (1'b0),
        .CTL_TX_SEND_LFI                        (1'b0),
        .CTL_TX_SEND_RFI                        (~stat_rx_aligned),
        .CTL_TX_TEST_PATTERN                    (1'b0),
        .CTL_RX_TEST_PATTERN                    (1'b0),
        .CTL_RX_FORCE_RESYNC                    (1'b0),
        .CTL_TX_PAUSE_ENABLE                    (9'd0),
        .CTL_RX_PAUSE_ENABLE                    (9'd0),
        .CTL_TX_PAUSE_REQ                       (9'd0),
        .CTL_RX_PAUSE_ACK                       (9'd0),
        .CTL_TX_RESEND_PAUSE                    (1'b0),
        .CTL_TX_LANE0_VLM_BIP7_OVERRIDE         (1'b0),
        .CTL_TX_LANE0_VLM_BIP7_OVERRIDE_VALUE   (8'd0),
        .CTL_TX_PTP_VLANE_ADJUST_MODE           (1'b0),
        .CTL_TX_SYSTEMTIMERIN                   (80'd0),
        .CTL_RX_SYSTEMTIMERIN                   (80'd0),
        .CTL_RX_ENABLE_GCP                      (1'b0),
        .CTL_RX_ENABLE_GPP                      (1'b0),
        .CTL_RX_ENABLE_PCP                      (1'b0),
        .CTL_RX_ENABLE_PPP                      (1'b0),
        .CTL_RX_CHECK_ETYPE_GCP                 (1'b0),
        .CTL_RX_CHECK_ETYPE_GPP                 (1'b0),
        .CTL_RX_CHECK_ETYPE_PCP                 (1'b0),
        .CTL_RX_CHECK_ETYPE_PPP                 (1'b0),
        .CTL_RX_CHECK_MCAST_GCP                 (1'b0),
        .CTL_RX_CHECK_MCAST_GPP                 (1'b0),
        .CTL_RX_CHECK_MCAST_PCP                 (1'b0),
        .CTL_RX_CHECK_MCAST_PPP                 (1'b0),
        .CTL_RX_CHECK_OPCODE_GCP                (1'b0),
        .CTL_RX_CHECK_OPCODE_GPP                (1'b0),
        .CTL_RX_CHECK_OPCODE_PCP                (1'b0),
        .CTL_RX_CHECK_OPCODE_PPP                (1'b0),
        .CTL_RX_CHECK_SA_GCP                    (1'b0),
        .CTL_RX_CHECK_SA_GPP                    (1'b0),
        .CTL_RX_CHECK_SA_PCP                    (1'b0),
        .CTL_RX_CHECK_SA_PPP                    (1'b0),
        .CTL_RX_CHECK_UCAST_GCP                 (1'b0),
        .CTL_RX_CHECK_UCAST_GPP                 (1'b0),
        .CTL_RX_CHECK_UCAST_PCP                 (1'b0),
        .CTL_RX_CHECK_UCAST_PPP                 (1'b0),
        .CTL_TX_PAUSE_QUANTA0                   (16'd0),
        .CTL_TX_PAUSE_QUANTA1                   (16'd0),
        .CTL_TX_PAUSE_QUANTA2                   (16'd0),
        .CTL_TX_PAUSE_QUANTA3                   (16'd0),
        .CTL_TX_PAUSE_QUANTA4                   (16'd0),
        .CTL_TX_PAUSE_QUANTA5                   (16'd0),
        .CTL_TX_PAUSE_QUANTA6                   (16'd0),
        .CTL_TX_PAUSE_QUANTA7                   (16'd0),
        .CTL_TX_PAUSE_QUANTA8                   (16'd0),
        .CTL_TX_PAUSE_REFRESH_TIMER0            (16'd0),
        .CTL_TX_PAUSE_REFRESH_TIMER1            (16'd0),
        .CTL_TX_PAUSE_REFRESH_TIMER2            (16'd0),
        .CTL_TX_PAUSE_REFRESH_TIMER3            (16'd0),
        .CTL_TX_PAUSE_REFRESH_TIMER4            (16'd0),
        .CTL_TX_PAUSE_REFRESH_TIMER5            (16'd0),
        .CTL_TX_PAUSE_REFRESH_TIMER6            (16'd0),
        .CTL_TX_PAUSE_REFRESH_TIMER7            (16'd0),
        .CTL_TX_PAUSE_REFRESH_TIMER8            (16'd0),
        .RSFEC_BYPASS_RX_DIN                    (330'd0),
        .RSFEC_BYPASS_RX_DIN_CW_START           (1'b0),
        .RSFEC_BYPASS_TX_DIN                    (330'd0),
        .RSFEC_BYPASS_TX_DIN_CW_START           (1'b0),
        .TX_DATAIN0                             (128'd0),
        .TX_DATAIN1                             (128'd0),
        .TX_DATAIN2                             (128'd0),
        .TX_DATAIN3                             (128'd0),
        .TX_ENAIN0                              (1'b0),
        .TX_ENAIN1                              (1'b0),
        .TX_ENAIN2                              (1'b0),
        .TX_ENAIN3                              (1'b0),
        .TX_SOPIN0                              (1'b0),
        .TX_SOPIN1                              (1'b0),
        .TX_SOPIN2                              (1'b0),
        .TX_SOPIN3                              (1'b0),
        .TX_EOPIN0                              (1'b0),
        .TX_EOPIN1                              (1'b0),
        .TX_EOPIN2                              (1'b0),
        .TX_EOPIN3                              (1'b0),
        .TX_ERRIN0                              (1'b0),
        .TX_ERRIN1                              (1'b0),
        .TX_ERRIN2                              (1'b0),
        .TX_ERRIN3                              (1'b0),
        .TX_MTYIN0                              (4'd0),
        .TX_MTYIN1                              (4'd0),
        .TX_MTYIN2                              (4'd0),
        .TX_MTYIN3                              (4'd0),
        .TX_PREIN                               (56'h55_5555_5555_5555),
        .TX_PTP_1588OP_IN                       (2'd0),
        .TX_PTP_CHKSUM_OFFSET_IN                (16'd0),
        .TX_PTP_RXTSTAMP_IN                     (64'd0),
        .TX_PTP_TAG_FIELD_IN                    (16'd0),
        .TX_PTP_TSTAMP_OFFSET_IN                (16'd0),
        .TX_PTP_UPD_CHKSUM_IN                   (1'b0),
        .TX_RDYOUT                              (tx_rdyout),
        .TX_SERDES_DATA0                        (cmac_tx_d[0]),
        .TX_SERDES_DATA1                        (cmac_tx_d[1]),
        .TX_SERDES_DATA2                        (cmac_tx_d[2]),
        .TX_SERDES_DATA3                        (cmac_tx_d[3]),
        .TX_SERDES_ALT_DATA0                    (cmac_tx_ad[0]),
        .TX_SERDES_ALT_DATA1                    (cmac_tx_ad[1]),
        .TX_SERDES_ALT_DATA2                    (cmac_tx_ad[2]),
        .TX_SERDES_ALT_DATA3                    (cmac_tx_ad[3]),
        .RX_SERDES_DATA0                        (cmac_rx_d[0]),
        .RX_SERDES_DATA1                        (cmac_rx_d[1]),
        .RX_SERDES_DATA2                        (cmac_rx_d[2]),
        .RX_SERDES_DATA3                        (cmac_rx_d[3]),
        .RX_SERDES_DATA4                        (32'd0),
        .RX_SERDES_DATA5                        (32'd0),
        .RX_SERDES_DATA6                        (32'd0),
        .RX_SERDES_DATA7                        (32'd0),
        .RX_SERDES_DATA8                        (32'd0),
        .RX_SERDES_DATA9                        (32'd0),
        .RX_SERDES_ALT_DATA0                    (cmac_rx_ad[0]),
        .RX_SERDES_ALT_DATA1                    (cmac_rx_ad[1]),
        .RX_SERDES_ALT_DATA2                    (cmac_rx_ad[2]),
        .RX_SERDES_ALT_DATA3                    (cmac_rx_ad[3]),
        .STAT_RX_ALIGNED                        (stat_rx_aligned),
        .STAT_RX_STATUS                         (stat_rx_status),
        .STAT_RX_RSFEC_LANE_ALIGNMENT_STATUS    (stat_rx_rsfec_lane_alignment_status),
        .STAT_RX_RSFEC_AM_LOCK0                 (stat_rx_rsfec_am_lock0),
        .STAT_RX_RSFEC_AM_LOCK1                 (stat_rx_rsfec_am_lock1),
        .STAT_RX_RSFEC_AM_LOCK2                 (stat_rx_rsfec_am_lock2),
        .STAT_RX_RSFEC_AM_LOCK3                 (stat_rx_rsfec_am_lock3)
    );

    // Count PRBS-31 RX error cycles per lane in rx_usrclk2 domain
    reg [31:0] prbs_err_any_q = 32'd0;
    reg [31:0] rx_word_cnt_q  = 32'd0;
    always @(posedge rx_usrclk2) begin
        if (!rx_reset_done || vio_ctrl[10]) begin
            prbs_err_any_q <= 32'd0;
            rx_word_cnt_q  <= 32'd0;
        end else begin
            rx_word_cnt_q <= rx_word_cnt_q + 32'd1;
            if (|rxprbserr && prbs_err_any_q != 32'hFFFF_FFFF) begin
                prbs_err_any_q <= prbs_err_any_q + 32'd1;
            end
        end
    end

    // Measure tx_usrclk2 (expect 322,265,625 Hz) and rx_usrclk2 over 1.00000000 s sys_clk gate
    reg [3:0] tx_div16_q = 4'd0;
    reg [3:0] rx_div16_q = 4'd0;
    always @(posedge tx_usrclk2) tx_div16_q <= tx_div16_q + 4'd1;
    always @(posedge rx_usrclk2) rx_div16_q <= rx_div16_q + 4'd1;

    (* ASYNC_REG = "TRUE" *) reg [2:0] tx_sync_q = 3'b000, rx_sync_q = 3'b000;
    reg [26:0] gate_cnt_q = 27'd0;
    reg [27:0] tx_acc_q   = 28'd0, rx_acc_q = 28'd0;
    reg [31:0] tx_hz_q    = 32'd0, rx_hz_q  = 32'd0;
    always @(posedge sys_clk) begin
        tx_sync_q <= {tx_sync_q[1:0], tx_div16_q[3]};
        rx_sync_q <= {rx_sync_q[1:0], rx_div16_q[3]};
        if (gate_cnt_q == 27'd99_999_999) begin
            gate_cnt_q <= 27'd0;
            tx_hz_q    <= { (tx_acc_q + ((tx_sync_q[2:1] == 2'b01) ? 28'd1 : 28'd0)), 4'b0000 };
            rx_hz_q    <= { (rx_acc_q + ((rx_sync_q[2:1] == 2'b01) ? 28'd1 : 28'd0)), 4'b0000 };
            tx_acc_q   <= 28'd0;
            rx_acc_q   <= 28'd0;
        end else begin
            gate_cnt_q <= gate_cnt_q + 27'd1;
            if (tx_sync_q[2:1] == 2'b01) tx_acc_q <= tx_acc_q + 28'd1;
            if (rx_sync_q[2:1] == 2'b01) rx_acc_q <= rx_acc_q + 28'd1;
        end
    end

    wire [23:0] link_raw = {
        tx_rdyout,
        stat_rx_status,
        stat_rx_aligned,
        stat_rx_rsfec_lane_alignment_status,
        stat_rx_rsfec_am_lock3,
        stat_rx_rsfec_am_lock2,
        stat_rx_rsfec_am_lock1,
        stat_rx_rsfec_am_lock0,
        rxprbserr,          // [15:12]
        rxcdrlock,          // [11:8]
        gtpowergood,        // [7:4]
        rx_cdr_stable,      // [3]
        rx_reset_done,      // [2]
        tx_reset_done,      // [1]
        qpll0lock           // [0]
    };
    (* ASYNC_REG = "TRUE" *) reg [23:0] lnk_meta_q = 24'd0, lnk_sync_q = 24'd0;
    (* ASYNC_REG = "TRUE" *) reg [31:0] err_meta_q = 32'd0, err_sync_q = 32'd0;
    (* ASYNC_REG = "TRUE" *) reg [31:0] wcnt_meta_q= 32'd0, wcnt_sync_q= 32'd0;
    always @(posedge sys_clk) begin
        lnk_meta_q  <= link_raw;       lnk_sync_q  <= lnk_meta_q;
        err_meta_q  <= prbs_err_any_q; err_sync_q  <= err_meta_q;
        wcnt_meta_q <= rx_word_cnt_q;  wcnt_sync_q <= wcnt_meta_q;
    end

    wire [31:0] vio_stat0 = {
        lnk_sync_q,
        1'b0,
        gpio_sync_q
    };

    vio_0 u_vio (
        .clk        (sys_clk),
        .probe_in0  (vio_stat0),
        .probe_in1  (tx_hz_q),
        .probe_in2  (rx_hz_q),
        .probe_in3  (err_sync_q),
        .probe_in4  (wcnt_sync_q),
        .probe_out0 (vio_ctrl)
    );

endmodule
