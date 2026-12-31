// SPDX-License-Identifier: GPL-3.0-or-later
// Multiplexed 13-pin open-drain QSFP28 SFF-8636 I2C (100 kHz, 9-clock bus-clear, clock-stretching
// aware, hardware auto-scanner + 4-byte burst read / 1-byte write) for volatile-JTAG diagnostics
// on XCKU5P_SINGLE_QSFP.
//
// Electrical safety: ALL 13 candidate 3.3V HD-bank pins (verified EXT_PULL_HIGH in Step 2) use
// true open-drain IOBUFs (.I(1'b0), .T(~pull_low), DRIVE=4mA, SLEW=SLOW) and boot in High-Z.
// No pin is ever driven push-pull high.

`timescale 1ns / 1ps

module fwe_qsfp_i2c_probe (
    input  wire        sys_clk_p,
    input  wire        sys_clk_n,
    inout  wire [12:0] qsfp_cand_io,
    input  wire [6:0]  tied_low_in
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

    // VIO command words:
    //   vio_cmd0:
    //     [0]     = manual_req_toggle
    //     [1]     = manual_is_write
    //     [8:2]   = manual_dev_addr[6:0]
    //     [16:9]  = manual_reg_addr[7:0]
    //     [24:17] = manual_wr_data[7:0]
    //     [28:25] = manual_sda_idx[3:0] (0..12; >=13 disables SDA pull)
    //     [31]    = manual_bus_clear (prepend 9-clock bus clear before manual txn)
    //   vio_cmd1:
    //     [12:0]  = manual_gpio_pull_low[12:0] (1 = pull low open-drain, 0 = High-Z)
    //     [16:13] = manual_scl_idx[3:0] (0..12; >=13 disables SCL pull)
    //     [31]    = scan_req_toggle (toggle to run 0.4s hardware auto-scan across all triples)
    wire [31:0] vio_cmd0;
    wire [31:0] vio_cmd1;

    reg         scan_active_q      = 1'b0;
    reg  [3:0]  scan_m_q           = 4'd13;
    reg  [3:0]  scan_scl_q         = 4'd0;
    reg  [3:0]  scan_sda_q         = 4'd0;

    reg         scl_pull_low_q     = 1'b0;
    reg         sda_pull_low_q     = 1'b0;

    wire [3:0]  active_scl_idx     = scan_active_q ? scan_scl_q : vio_cmd1[16:13];
    wire [3:0]  active_sda_idx     = scan_active_q ? scan_sda_q : vio_cmd0[28:25];
    wire [12:0] scan_gpio_mask     = (scan_m_q < 4'd13) ? (13'd1 << scan_m_q) : 13'd0;
    wire [12:0] active_gpio_mask   = scan_active_q ? scan_gpio_mask : vio_cmd1[12:0];

    wire [12:0] cand_raw;
    genvar gk;
    generate
        for (gk = 0; gk < 13; gk = gk + 1) begin : g_cand_iobuf
            wire pull_low = ((active_scl_idx == gk[3:0]) ? scl_pull_low_q : 1'b0)
                          | ((active_sda_idx == gk[3:0]) ? sda_pull_low_q : 1'b0)
                          | active_gpio_mask[gk];
            IOBUF u_iobuf (
                .I  (1'b0),
                .O  (cand_raw[gk]),
                .T  (~pull_low),
                .IO (qsfp_cand_io[gk])
            );
        end
    endgenerate

    (* ASYNC_REG = "TRUE" *) reg [12:0] cand_meta_q = 13'h1FFF, cand_sync_q = 13'h1FFF;
    (* ASYNC_REG = "TRUE" *) reg [6:0]  low_meta_q  = 7'h00,    low_sync_q  = 7'h00;
    always @(posedge sys_clk) begin
        cand_meta_q <= cand_raw;
        cand_sync_q <= cand_meta_q;
        low_meta_q  <= tied_low_in;
        low_sync_q  <= low_meta_q;
    end

    wire scl_in = (active_scl_idx < 4'd13) ? cand_sync_q[active_scl_idx] : 1'b1;
    wire sda_in = (active_sda_idx < 4'd13) ? cand_sync_q[active_sda_idx] : 1'b1;

    // 25 kHz quarter-period tick at 100 MHz: 1000 cycles = 10.0 us -> T_LOW >= 10 us, T_HIGH = 20 us
    // (exceeds SFF-8636 / SMBus t_LOW >= 4.7 us minimum even when transceiver MCU runs in LPMode sleep clock)
    localparam [9:0] QUARTER_TICKS = 10'd999;
    reg [9:0] tick_cnt_q = 10'd0;

    localparam [4:0]
        ST_IDLE         = 5'd0,
        ST_CLR_LOW      = 5'd1,
        ST_CLR_HIGH     = 5'd2,
        ST_CLR_STOP_A   = 5'd3,
        ST_CLR_STOP_B   = 5'd4,
        ST_CLR_STOP_C   = 5'd5,
        ST_START_A      = 5'd6,
        ST_START_B      = 5'd7,
        ST_TX_LOW       = 5'd8,
        ST_TX_HIGH      = 5'd9,
        ST_TX_HOLD      = 5'd10,
        ST_RSTART_A     = 5'd11,
        ST_RSTART_B     = 5'd12,
        ST_START_A_READ = 5'd13,
        ST_START_B_READ = 5'd14,
        ST_RX_LOW       = 5'd15,
        ST_RX_HIGH      = 5'd16,
        ST_RX_HOLD      = 5'd17,
        ST_STOP_A       = 5'd18,
        ST_STOP_B       = 5'd19,
        ST_STOP_C       = 5'd20;

    reg [4:0]  state_q         = ST_IDLE;
    reg        man_req_seen_q  = 1'b0;
    reg        scan_req_seen_q = 1'b0;
    reg        ack_toggle_q    = 1'b0;
    reg        busy_q          = 1'b0;
    reg [2:0]  err_mask_q      = 3'b000;
    reg        is_write_q      = 1'b0;
    reg [6:0]  dev_addr_q      = 7'h50;
    reg [7:0]  reg_addr_q      = 8'h00;
    reg [7:0]  wr_data_q       = 8'h00;
    reg [2:0]  step_idx_q      = 3'd0;
    reg [3:0]  bit_idx_q       = 4'd0;
    reg [3:0]  clr_cnt_q       = 4'd0;
    reg [7:0]  shreg_q         = 8'h00;
    reg [31:0] rd_data_q       = 32'h0000_0000;
    reg [15:0] stretch_cnt_q   = 16'd0;

    // Auto-scanner state:
    //   phase 0: settle 10 us after changing scan_m_q
    //   phase 1: trigger I2C probe on (scan_m_q, scan_scl_q, scan_sda_q)
    //   phase 2: wait for I2C engine completion, record hit if err_mask_q == 0, advance indices
    reg [1:0]  scan_phase_q    = 2'd0;
    reg [9:0]  settle_cnt_q    = 10'd0;
    reg        engine_start_q  = 1'b0;
    reg        engine_bclear_q = 1'b0;
    reg [12:0] pair_hit_m13 [0:12];
    reg [31:0] hit_slot_q   [0:3];
    reg [3:0]  hit_count_q     = 4'd0;
    integer ii;
    initial begin
        for (ii = 0; ii < 13; ii = ii + 1) pair_hit_m13[ii] = 13'd0;
        for (ii = 0; ii < 4;  ii = ii + 1) hit_slot_q[ii]   = 32'd0;
    end

    // Helper: advance (scan_m_q, scan_scl_q, scan_sda_q) across m in {13, 0..12}, scl in 0..12, sda in 0..12
    always @(posedge sys_clk) begin
        engine_start_q <= 1'b0;

        // 1. Auto-scan outer sequencer
        if (!scan_active_q) begin
            if (vio_cmd1[31] != scan_req_seen_q && state_q == ST_IDLE) begin
                scan_req_seen_q <= vio_cmd1[31];
                scan_active_q   <= 1'b1;
                scan_m_q        <= 4'd13; // First test with MOD_SEL_L = High-Z (all 13 pins released)
                scan_scl_q      <= 4'd0;
                scan_sda_q      <= 4'd0;
                scan_phase_q    <= 2'd0;
                settle_cnt_q    <= 10'd0;
                hit_count_q     <= 4'd0;
                for (ii = 0; ii < 13; ii = ii + 1) pair_hit_m13[ii] <= 13'd0;
                for (ii = 0; ii < 4;  ii = ii + 1) hit_slot_q[ii]   <= 32'd0;
            end
        end else begin
            case (scan_phase_q)
                2'd0: begin
                    // 10 us settle after changing scan_m_q so external pull-ups / module ModSel settle
                    if (settle_cnt_q != 10'd999) begin
                        settle_cnt_q <= settle_cnt_q + 10'd1;
                    end else begin
                        settle_cnt_q <= 10'd0;
                        scan_phase_q <= 2'd1;
                    end
                end

                2'd1: begin
                    if (scan_scl_q == scan_sda_q ||
                        scan_scl_q == scan_m_q   ||
                        scan_sda_q == scan_m_q   ||
                        (scan_m_q != 4'd13 && pair_hit_m13[scan_scl_q][scan_sda_q]) ||
                        !cand_sync_q[scan_scl_q] ||
                        !cand_sync_q[scan_sda_q]) begin
                        // Skip invalid or already-matched-at-m13 pair immediately
                        scan_phase_q <= 2'd3;
                    end else if (state_q == ST_IDLE && !engine_start_q) begin
                        engine_start_q  <= 1'b1;
                        engine_bclear_q <= 1'b1;
                        scan_phase_q    <= 2'd2;
                    end
                end

                2'd2: begin
                    if (!engine_start_q && state_q == ST_IDLE) begin
                        if (err_mask_q == 3'b000) begin
                            if (scan_m_q == 4'd13) begin
                                pair_hit_m13[scan_scl_q][scan_sda_q] <= 1'b1;
                            end
                            if (hit_count_q < 4'd4) begin
                                // Pack: [31]=valid, [27:24]=m_idx, [23:20]=scl_idx, [19:16]=sda_idx, [15:0]={byte0, byte1}
                                hit_slot_q[hit_count_q[1:0]] <= {
                                    1'b1, 3'b000,
                                    scan_m_q,
                                    scan_scl_q,
                                    scan_sda_q,
                                    rd_data_q[31:16]
                                };
                            end
                            if (hit_count_q != 4'hF) begin
                                hit_count_q <= hit_count_q + 4'd1;
                            end
                        end
                        scan_phase_q <= 2'd3;
                    end
                end

                2'd3: begin
                    // Advance sda -> scl -> m ({13, 0..12})
                    if (scan_sda_q != 4'd12) begin
                        scan_sda_q   <= scan_sda_q + 4'd1;
                        scan_phase_q <= 2'd1;
                    end else begin
                        scan_sda_q <= 4'd0;
                        if (scan_scl_q != 4'd12) begin
                            scan_scl_q   <= scan_scl_q + 4'd1;
                            scan_phase_q <= 2'd1;
                        end else begin
                            scan_scl_q   <= 4'd0;
                            settle_cnt_q <= 10'd0;
                            if (scan_m_q == 4'd13) begin
                                scan_m_q     <= 4'd0;
                                scan_phase_q <= 2'd0;
                            end else if (scan_m_q != 4'd12) begin
                                scan_m_q     <= scan_m_q + 4'd1;
                                scan_phase_q <= 2'd0;
                            end else begin
                                scan_active_q <= 1'b0;
                                ack_toggle_q  <= ~ack_toggle_q;
                            end
                        end
                    end
                end
            endcase
        end

        // 2. Inner 100 kHz open-drain I2C engine
        if (state_q == ST_IDLE) begin
            scl_pull_low_q <= 1'b0;
            sda_pull_low_q <= 1'b0;
            busy_q         <= scan_active_q;
            tick_cnt_q     <= 10'd0;

            if (engine_start_q) begin
                is_write_q    <= 1'b0;
                dev_addr_q    <= 7'h50;
                reg_addr_q    <= 8'h00;
                wr_data_q     <= 8'h00;
                err_mask_q    <= 3'b000;
                busy_q        <= 1'b1;
                step_idx_q    <= 3'd0;
                clr_cnt_q     <= 4'd9;
                state_q       <= engine_bclear_q ? ST_CLR_LOW : ST_START_A;
            end else if (!scan_active_q && vio_cmd0[0] != man_req_seen_q) begin
                man_req_seen_q <= vio_cmd0[0];
                is_write_q     <= vio_cmd0[1];
                dev_addr_q     <= vio_cmd0[8:2];
                reg_addr_q     <= vio_cmd0[16:9];
                wr_data_q      <= vio_cmd0[24:17];
                err_mask_q     <= 3'b000;
                busy_q         <= 1'b1;
                step_idx_q     <= 3'd0;
                clr_cnt_q      <= 4'd9;
                state_q        <= vio_cmd0[31] ? ST_CLR_LOW : ST_START_A;
            end
        end else begin
            // Clock-stretching wait whenever SCL is released high
            if (!scl_pull_low_q && !scl_in &&
                (state_q == ST_CLR_HIGH || state_q == ST_CLR_STOP_B ||
                 state_q == ST_TX_HIGH  || state_q == ST_RX_HIGH    ||
                 state_q == ST_STOP_B   || state_q == ST_RSTART_B)) begin
                if (stretch_cnt_q != 16'hFFFF) begin
                    stretch_cnt_q <= stretch_cnt_q + 16'd1;
                end else begin
                    err_mask_q[2] <= 1'b1;
                    state_q       <= ST_STOP_A;
                    tick_cnt_q    <= 10'd0;
                end
            end else if (tick_cnt_q != QUARTER_TICKS) begin
                tick_cnt_q <= tick_cnt_q + 10'd1;
            end else begin
                tick_cnt_q    <= 10'd0;
                stretch_cnt_q <= 16'd0;

                case (state_q)
                    ST_CLR_LOW: begin
                        scl_pull_low_q <= 1'b1;
                        sda_pull_low_q <= 1'b0;
                        state_q        <= ST_CLR_HIGH;
                    end

                    ST_CLR_HIGH: begin
                        scl_pull_low_q <= 1'b0;
                        sda_pull_low_q <= 1'b0;
                        if (clr_cnt_q <= 4'd1) begin
                            state_q <= ST_CLR_STOP_A;
                        end else begin
                            clr_cnt_q <= clr_cnt_q - 4'd1;
                            state_q   <= ST_CLR_LOW;
                        end
                    end

                    ST_CLR_STOP_A: begin
                        scl_pull_low_q <= 1'b1;
                        sda_pull_low_q <= 1'b1;
                        state_q        <= ST_CLR_STOP_B;
                    end

                    ST_CLR_STOP_B: begin
                        scl_pull_low_q <= 1'b0;
                        sda_pull_low_q <= 1'b1;
                        state_q        <= ST_CLR_STOP_C;
                    end

                    ST_CLR_STOP_C: begin
                        scl_pull_low_q <= 1'b0;
                        sda_pull_low_q <= 1'b0;
                        state_q        <= ST_START_A;
                    end

                    ST_START_A: begin
                        scl_pull_low_q <= 1'b0;
                        sda_pull_low_q <= 1'b1;
                        state_q        <= ST_START_B;
                    end

                    ST_START_B: begin
                        scl_pull_low_q <= 1'b1;
                        shreg_q        <= {dev_addr_q, 1'b0};
                        bit_idx_q      <= 4'd8;
                        step_idx_q     <= 3'd0;
                        state_q        <= ST_TX_LOW;
                    end

                    ST_TX_LOW: begin
                        scl_pull_low_q <= 1'b1;
                        if (bit_idx_q != 4'd0) begin
                            sda_pull_low_q <= ~shreg_q[bit_idx_q - 4'd1];
                        end else begin
                            sda_pull_low_q <= 1'b0;
                        end
                        state_q <= ST_TX_HIGH;
                    end

                    ST_TX_HIGH: begin
                        scl_pull_low_q <= 1'b0;
                        state_q        <= ST_TX_HOLD;
                    end

                    ST_TX_HOLD: begin
                        if (bit_idx_q == 4'd0) begin
                            if (sda_in) begin
                                err_mask_q[0]  <= 1'b1;
                                if (step_idx_q == 3'd0) err_mask_q[1] <= 1'b1;
                                scl_pull_low_q <= 1'b1;
                                state_q        <= ST_STOP_A;
                            end else begin
                                scl_pull_low_q <= 1'b1;
                                case (step_idx_q)
                                    3'd0: begin
                                        shreg_q    <= reg_addr_q;
                                        bit_idx_q  <= 4'd8;
                                        step_idx_q <= 3'd1;
                                        state_q    <= ST_TX_LOW;
                                    end
                                    3'd1: begin
                                        if (is_write_q) begin
                                            shreg_q    <= wr_data_q;
                                            bit_idx_q  <= 4'd8;
                                            step_idx_q <= 3'd2;
                                            state_q    <= ST_TX_LOW;
                                        end else begin
                                            state_q    <= ST_RSTART_A;
                                        end
                                    end
                                    3'd2: begin
                                        if (is_write_q) begin
                                            state_q <= ST_STOP_A;
                                        end else begin
                                            rd_data_q  <= 32'd0;
                                            shreg_q    <= 8'd0;
                                            bit_idx_q  <= 4'd8;
                                            step_idx_q <= 3'd3;
                                            state_q    <= ST_RX_LOW;
                                        end
                                    end
                                    default: state_q <= ST_STOP_A;
                                endcase
                            end
                        end else begin
                            scl_pull_low_q <= 1'b1;
                            bit_idx_q      <= bit_idx_q - 4'd1;
                            state_q        <= ST_TX_LOW;
                        end
                    end

                    ST_RSTART_A: begin
                        scl_pull_low_q <= 1'b1;
                        sda_pull_low_q <= 1'b0;
                        state_q        <= ST_RSTART_B;
                    end

                    ST_RSTART_B: begin
                        scl_pull_low_q <= 1'b0;
                        sda_pull_low_q <= 1'b0;
                        state_q        <= ST_START_A_READ;
                    end

                    ST_START_A_READ: begin
                        scl_pull_low_q <= 1'b0;
                        sda_pull_low_q <= 1'b1;
                        state_q        <= ST_START_B_READ;
                    end

                    ST_START_B_READ: begin
                        scl_pull_low_q <= 1'b1;
                        shreg_q        <= {dev_addr_q, 1'b1};
                        bit_idx_q      <= 4'd8;
                        step_idx_q     <= 3'd2;
                        state_q        <= ST_TX_LOW;
                    end

                    ST_RX_LOW: begin
                        scl_pull_low_q <= 1'b1;
                        if (bit_idx_q != 4'd0) begin
                            sda_pull_low_q <= 1'b0;
                        end else begin
                            sda_pull_low_q <= (step_idx_q != 3'd6);
                        end
                        state_q <= ST_RX_HIGH;
                    end

                    ST_RX_HIGH: begin
                        scl_pull_low_q <= 1'b0;
                        state_q        <= ST_RX_HOLD;
                    end

                    ST_RX_HOLD: begin
                        scl_pull_low_q <= 1'b1;
                        if (bit_idx_q != 4'd0) begin
                            shreg_q[bit_idx_q - 4'd1] <= sda_in;
                            bit_idx_q                 <= bit_idx_q - 4'd1;
                            state_q                   <= ST_RX_LOW;
                        end else begin
                            case (step_idx_q)
                                3'd3: rd_data_q[31:24] <= shreg_q;
                                3'd4: rd_data_q[23:16] <= shreg_q;
                                3'd5: rd_data_q[15:8]  <= shreg_q;
                                3'd6: rd_data_q[7:0]   <= shreg_q;
                                default: ;
                            endcase
                            if (step_idx_q == 3'd6) begin
                                state_q <= ST_STOP_A;
                            end else begin
                                shreg_q    <= 8'd0;
                                bit_idx_q  <= 4'd8;
                                step_idx_q <= step_idx_q + 3'd1;
                                state_q    <= ST_RX_LOW;
                            end
                        end
                    end

                    ST_STOP_A: begin
                        scl_pull_low_q <= 1'b1;
                        sda_pull_low_q <= 1'b1;
                        state_q        <= ST_STOP_B;
                    end

                    ST_STOP_B: begin
                        scl_pull_low_q <= 1'b0;
                        sda_pull_low_q <= 1'b1;
                        state_q        <= ST_STOP_C;
                    end

                    ST_STOP_C: begin
                        scl_pull_low_q <= 1'b0;
                        sda_pull_low_q <= 1'b0;
                        if (!scan_active_q) begin
                            busy_q       <= 1'b0;
                            ack_toggle_q <= ~ack_toggle_q;
                        end
                        state_q <= ST_IDLE;
                    end

                    default: state_q <= ST_IDLE;
                endcase
            end
        end
    end

    wire [31:0] vio_status = {
        hit_count_q,                // [31:28] total 0x50 hits found by auto-scanner
        scan_active_q,              // [27]
        err_mask_q,                 // [26:24] {stretch_timeout, addr_nack, any_nack}
        busy_q,                     // [23]
        ack_toggle_q,               // [22]
        2'b00,                      // [21:20]
        low_sync_q,                 // [19:13] tied_low_in[6:0]
        cand_sync_q                 // [12:0]  qsfp_cand_io[12:0]
    };

    vio_0 u_vio_i2c (
        .clk        (sys_clk),
        .probe_in0  (vio_status),
        .probe_in1  (rd_data_q),
        .probe_in2  (hit_slot_q[0]),
        .probe_in3  (hit_slot_q[1]),
        .probe_in4  (hit_slot_q[2]),
        .probe_in5  (hit_slot_q[3]),
        .probe_out0 (vio_cmd0),
        .probe_out1 (vio_cmd1)
    );

endmodule
