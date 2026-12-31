// SPDX-License-Identifier: GPL-3.0-or-later
// Pure-input 3.3V HD-bank pin monitor + 8x GTY MGTREFCLK frequency counter
// for volatile-JTAG board pinout & refclk discovery on XCKU5P_SINGLE_QSFP.
// Drives ZERO output pins.

`timescale 1ns / 1ps

module fwe_qsfp_input_probe (
    input  wire        sys_clk_p,
    input  wire        sys_clk_n,
    input  wire [23:0] bank_84,
    input  wire [23:0] bank_86,
    input  wire [23:0] bank_87,
    input  wire [7:0]  gty_refclk_p,
    input  wire [7:0]  gty_refclk_n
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

    // 2-FF input synchronizers for all 72 HD-bank pins
    (* ASYNC_REG = "TRUE" *) reg [23:0] bank_84_meta = 24'd0, bank_84_sync = 24'd0;
    (* ASYNC_REG = "TRUE" *) reg [23:0] bank_86_meta = 24'd0, bank_86_sync = 24'd0;
    (* ASYNC_REG = "TRUE" *) reg [23:0] bank_87_meta = 24'd0, bank_87_sync = 24'd0;

    always @(posedge sys_clk) begin
        bank_84_meta <= bank_84;
        bank_84_sync <= bank_84_meta;
        bank_86_meta <= bank_86;
        bank_86_sync <= bank_86_meta;
        bank_87_meta <= bank_87;
        bank_87_sync <= bank_87_meta;
    end

    // Deterministic 1.00000000 s gate at 100.000 MHz (100,000,000 cycles)
    localparam [26:0] GATE_LAST = 27'd99_999_999;
    reg [26:0] gate_cnt_q   = 27'd0;
    reg [31:0] window_seq_q = 32'd0;
    wire       gate_wrap    = (gate_cnt_q == GATE_LAST);

    always @(posedge sys_clk) begin
        if (gate_wrap) begin
            gate_cnt_q   <= 27'd0;
            window_seq_q <= window_seq_q + 32'd1;
        end else begin
            gate_cnt_q   <= gate_cnt_q + 27'd1;
        end
    end

    // 8x GTY MGTREFCLK counters:
    //   [0] Quad 224 REFCLK0 (AB7/AB6)
    //   [1] Quad 224 REFCLK1 (Y7/Y6)
    //   [2] Quad 225 REFCLK0 (V7/V6)
    //   [3] Quad 225 REFCLK1 (T7/T6)
    //   [4] Quad 226 REFCLK0 (P7/P6)
    //   [5] Quad 226 REFCLK1 (M7/M6)
    //   [6] Quad 227 REFCLK0 (K7/K6)
    //   [7] Quad 227 REFCLK1 (H7/H6)
    // Each refclk toggles a divide-by-16 prescaler; its MSB (50% duty, period = 16*T_ref)
    // is synchronized via 3 ASYNC_REG FFs into sys_clk, and rising edges are counted over
    // 1.00000000 s, then multiplied by 16 to report exact Hz up to >600 MHz.
    reg [31:0] freq_hz_q [0:7];

    genvar gi;
    generate
        for (gi = 0; gi < 8; gi = gi + 1) begin : g_refclk
            wire odiv2_raw;
            wire gt_clk;

            IBUFDS_GTE4 #(
                .REFCLK_EN_TX_PATH  (1'b0),
                .REFCLK_HROW_CK_SEL (2'b00), // ODIV2 = O (divide by 1)
                .REFCLK_ICNTL_RX    (2'b00)
            ) u_ibufds_gte4 (
                .I     (gty_refclk_p[gi]),
                .IB    (gty_refclk_n[gi]),
                .CEB   (1'b0),
                .O     (),
                .ODIV2 (odiv2_raw)
            );

            BUFG_GT u_bufg_gt (
                .I       (odiv2_raw),
                .CE      (1'b1),
                .CEMASK  (1'b0),
                .CLR     (1'b0),
                .CLRMASK (1'b0),
                .DIV     (3'b000),
                .O       (gt_clk)
            );

            reg [3:0] prescale_q = 4'd0;
            always @(posedge gt_clk) begin
                prescale_q <= prescale_q + 4'd1;
            end

            (* ASYNC_REG = "TRUE" *) reg [2:0] div16_sync_q = 3'b000;
            reg [27:0] edge_acc_q = 28'd0;

            initial freq_hz_q[gi] = 32'd0;

            always @(posedge sys_clk) begin
                div16_sync_q <= {div16_sync_q[1:0], prescale_q[3]};
                if (gate_wrap) begin
                    freq_hz_q[gi] <= { ( edge_acc_q + ((div16_sync_q[2:1] == 2'b01) ? 28'd1 : 28'd0) ), 4'b0000 };
                    edge_acc_q    <= 28'd0;
                end else if (div16_sync_q[2:1] == 2'b01) begin
                    edge_acc_q    <= edge_acc_q + 28'd1;
                end
            end
        end
    endgenerate

    vio_0 u_vio (
        .clk        (sys_clk),
        .probe_in0  (bank_84_sync),
        .probe_in1  (bank_86_sync),
        .probe_in2  (bank_87_sync),
        .probe_in3  (window_seq_q),
        .probe_in4  (freq_hz_q[0]),
        .probe_in5  (freq_hz_q[1]),
        .probe_in6  (freq_hz_q[2]),
        .probe_in7  (freq_hz_q[3]),
        .probe_in8  (freq_hz_q[4]),
        .probe_in9  (freq_hz_q[5]),
        .probe_in10 (freq_hz_q[6]),
        .probe_in11 (freq_hz_q[7])
    );

endmodule
