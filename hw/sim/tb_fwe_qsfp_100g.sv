// SPDX-License-Identifier: GPL-3.0-or-later
// End-to-end xsim testbench for fwe_qsfp_100g (M9 Unified 100G QSFP28 + ICAPE3 + Remote Worker Bridge):
//   - Two cards back-to-back with 66-bit slip, lane permutation, P/N polarity inversion, inter-lane skew,
//     and programmable in-flight 64B/66B payload bit-error injection.
//   - Verifies QSPI reset default CTRL=0x0002_0005, auto-polarity lock, open-drain GPIO bit-bang,
//     PING->PONG RTT burst, BAR0 USER FIFOs, M9 Remote Worker Bridge (multi-chunk 4 KiB-crossing
//     REMOTE_AXI_WRITE & REMOTE_AXI_READ across DDR4/URAM with backpressure, REMOTE_AXIL_READ/WRITE
//     to internal 0x5xxx & external 0x6xxx FWE1 CSRs, CRC bit-error injection + hardware retry +
//     idempotent AXIL write deduplication, and invalid-address guards), and ICAPE3 IPROG hot-reload.

`timescale 1ns / 1ps

module tb_fiber_channel #(
    parameter int PERM0 = 2, parameter int PERM1 = 0, parameter int PERM2 = 3, parameter int PERM3 = 1,
    parameter logic [3:0] POL_INV = 4'b1010,
    parameter int SKEW0 = 0, parameter int SKEW1 = 3, parameter int SKEW2 = 1, parameter int SKEW3 = 5,
    parameter int INIT_SLIP0 = 13, parameter int INIT_SLIP1 = 41, parameter int INIT_SLIP2 = 7, parameter int INIT_SLIP3 = 59
) (
    input  wire          clk,
    input  wire [255:0]  tx_data,
    input  wire [23:0]   tx_hdr,
    input  wire [3:0]    rx_slip,
    input  wire          inject_data_err_arm,
    output logic         inject_data_err_fired,
    output logic [255:0] rx_data,
    output logic [23:0]  rx_hdr
);
    localparam int PERM [0:3] = '{PERM0, PERM1, PERM2, PERM3};
    localparam int SKEW [0:3] = '{SKEW0, SKEW1, SKEW2, SKEW3};
    localparam int ISLP [0:3] = '{INIT_SLIP0, INIT_SLIP1, INIT_SLIP2, INIT_SLIP3};

    logic [65:0] skew_pipe [0:3][0:7];
    logic [65:0] prev_blk  [0:3];
    logic        arm_prev_q = 1'b0;
    logic        armed_q    = 1'b0;

    always_ff @(posedge clk) begin
        arm_prev_q            <= inject_data_err_arm;
        inject_data_err_fired <= 1'b0;
        if (inject_data_err_arm && !arm_prev_q) begin
            armed_q <= 1'b1;
        end else if (armed_q && tx_hdr[1:0] == 2'b01) begin
            // Corrupt a live 64B/66B data block (sync header 2'b01) on lane 0!
            armed_q               <= 1'b0;
            inject_data_err_fired <= 1'b1;
        end
    end

    wire corrupt_lane0_now = armed_q && (tx_hdr[1:0] == 2'b01);

    genvar gp;
    generate
        for (gp = 0; gp < 4; gp = gp + 1) begin : g_ch_lane
            logic [6:0] bit_off_q = 7'(ISLP[gp]);
            always_ff @(posedge clk) begin
                logic [63:0]  src_d;
                logic [65:0]  raw66, pol66, cur66, slipped66;
                logic [131:0] cat132;
                src_d = tx_data[PERM[gp]*64 +: 64];
                if (PERM[gp] == 0 && corrupt_lane0_now) begin
                    src_d = src_d ^ 64'h0000_0000_0000_0001;
                end
                raw66 = {src_d, tx_hdr[PERM[gp]*6 +: 2]};
                pol66 = POL_INV[gp] ? ~raw66 : raw66;

                skew_pipe[gp][0] <= pol66;
                for (int s = 1; s < 8; s++) skew_pipe[gp][s] <= skew_pipe[gp][s - 1];

                cur66        = skew_pipe[gp][SKEW[gp]];
                prev_blk[gp] <= cur66;
                if (rx_slip[gp]) begin
                    bit_off_q <= (bit_off_q == 7'd65) ? 7'd0 : (bit_off_q + 7'd1);
                end

                cat132    = {cur66, prev_blk[gp]};
                slipped66 = cat132[bit_off_q +: 66];

                rx_hdr[gp*6 +: 6]    <= {4'b0000, slipped66[1:0]};
                rx_data[gp*64 +: 64] <= slipped66[65:2];
            end
        end
    endgenerate
endmodule

// Behavioral 256-bit AXI4 Slave (64 KiB DDR4 slice at 0x0000_0000 + 64 KiB URAM slice at 0x8019_0000)
// with deterministic READY backpressure stalls to verify AXI4 burst & 4 KiB-boundary compliance.
module tb_axi256_mem (
    input  wire          clk,
    input  wire          aresetn,
    input  wire [31:0]   s_axi_awaddr,
    input  wire [7:0]    s_axi_awlen,
    input  wire          s_axi_awvalid,
    output logic         s_axi_awready,
    input  wire [255:0]  s_axi_wdata,
    input  wire [31:0]   s_axi_wstrb,
    input  wire          s_axi_wlast,
    input  wire          s_axi_wvalid,
    output logic         s_axi_wready,
    output logic [1:0]   s_axi_bresp,
    output logic         s_axi_bvalid,
    input  wire          s_axi_bready,
    input  wire [31:0]   s_axi_araddr,
    input  wire [7:0]    s_axi_arlen,
    input  wire          s_axi_arvalid,
    output logic         s_axi_arready,
    output logic [255:0] s_axi_rdata,
    output logic [1:0]   s_axi_rresp,
    output logic         s_axi_rlast,
    output logic         s_axi_rvalid,
    input  wire          s_axi_rready
);
    logic [255:0] ddr_mem  [0:2047]; // 64 KiB @ 0x0000_0000..0x0000_FFFF
    logic [255:0] uram_mem [0:2047]; // 64 KiB @ 0x8019_8000..0x801A_7FFF

    initial begin
        for (int i = 0; i < 2048; i++) begin
            ddr_mem[i]  = 256'd0;
            uram_mem[i] = 256'd0;
        end
    end

    function automatic void write_beat(input logic [31:0] byte_addr, input logic [255:0] d);
        if (byte_addr < 32'h0001_0000) begin
            ddr_mem[byte_addr[15:5]] = d;
        end else if (byte_addr >= 32'h8019_8000 && byte_addr < 32'h801A_8000) begin
            uram_mem[(byte_addr - 32'h8019_8000) >> 5] = d;
        end
    endfunction

    function automatic logic [255:0] read_beat(input logic [31:0] byte_addr);
        if (byte_addr < 32'h0001_0000) begin
            return ddr_mem[byte_addr[15:5]];
        end else if (byte_addr >= 32'h8019_8000 && byte_addr < 32'h801A_8000) begin
            return uram_mem[(byte_addr - 32'h8019_8000) >> 5];
        end else begin
            return {8{32'hBAD0_ADD0}};
        end
    endfunction

    logic [2:0]  lfsr_q   = 3'd0;
    logic        wr_act_q = 1'b0;
    logic [31:0] wr_adr_q = 32'd0;
    logic [7:0]  wr_rem_q = 8'd0;

    logic        rd_act_q = 1'b0;
    logic [31:0] rd_adr_q = 32'd0;
    logic [7:0]  rd_rem_q = 8'd0;

    assign s_axi_awready = aresetn && !wr_act_q && !s_axi_bvalid && (lfsr_q != 3'd2);
    assign s_axi_wready  = aresetn && wr_act_q && (lfsr_q != 3'd5);
    assign s_axi_arready = aresetn && !rd_act_q && (lfsr_q != 3'd3);

    always_ff @(posedge clk) begin
        if (!aresetn) begin
            lfsr_q       <= 3'd0;
            wr_act_q     <= 1'b0;
            s_axi_bvalid <= 1'b0;
            s_axi_bresp  <= 2'b00;
            rd_act_q     <= 1'b0;
            s_axi_rvalid <= 1'b0;
            s_axi_rresp  <= 2'b00;
            s_axi_rlast  <= 1'b0;
            s_axi_rdata  <= 256'd0;
        end else begin
            lfsr_q <= lfsr_q + 3'd1;

            if (s_axi_awvalid && s_axi_awready) begin
                // Enforce strict AMBA AXI4 4 KiB burst-boundary rule!
                if (({2'b00, s_axi_awaddr[11:5]} + {1'b0, s_axi_awlen} + 9'd1) > 9'd128) begin
                    $fatal(1, "AXI4 4 KiB write boundary violation: awaddr=0x%08x awlen=%0d", s_axi_awaddr, s_axi_awlen);
                end
                wr_act_q <= 1'b1;
                wr_adr_q <= s_axi_awaddr;
                wr_rem_q <= s_axi_awlen;
            end

            if (s_axi_wvalid && s_axi_wready) begin
                if (s_axi_wstrb == 32'hFFFF_FFFF) begin
                    write_beat(wr_adr_q, s_axi_wdata);
                end
                if (wr_rem_q == 8'd0) begin
                    if (!s_axi_wlast) $fatal(1, "Expected WLAST=1 on final beat!");
                    wr_act_q     <= 1'b0;
                    s_axi_bvalid <= 1'b1;
                    s_axi_bresp  <= 2'b00;
                end else begin
                    if (s_axi_wlast) $fatal(1, "Premature WLAST=1 with %0d beats left!", wr_rem_q);
                    wr_adr_q <= wr_adr_q + 32'd32;
                    wr_rem_q <= wr_rem_q - 8'd1;
                end
            end else if (s_axi_bvalid && s_axi_bready) begin
                s_axi_bvalid <= 1'b0;
            end

            if (s_axi_arvalid && s_axi_arready) begin
                if (({2'b00, s_axi_araddr[11:5]} + {1'b0, s_axi_arlen} + 9'd1) > 9'd128) begin
                    $fatal(1, "AXI4 4 KiB read boundary violation: araddr=0x%08x arlen=%0d", s_axi_araddr, s_axi_arlen);
                end
                rd_act_q     <= 1'b1;
                rd_adr_q     <= s_axi_araddr + 32'd32;
                rd_rem_q     <= s_axi_arlen;
                s_axi_rvalid <= 1'b1;
                s_axi_rresp  <= 2'b00;
                s_axi_rdata  <= read_beat(s_axi_araddr);
                s_axi_rlast  <= (s_axi_arlen == 8'd0);
                if (s_axi_arlen == 8'd0) rd_act_q <= 1'b0;
            end else if (s_axi_rvalid && s_axi_rready) begin
                if (rd_act_q) begin
                    s_axi_rvalid <= 1'b1;
                    s_axi_rdata  <= read_beat(rd_adr_q);
                    s_axi_rlast  <= (rd_rem_q == 8'd1);
                    if (rd_rem_q == 8'd1) begin
                        rd_act_q <= 1'b0;
                    end else begin
                        rd_adr_q <= rd_adr_q + 32'd32;
                        rd_rem_q <= rd_rem_q - 8'd1;
                    end
                end else begin
                    s_axi_rvalid <= 1'b0;
                    s_axi_rlast  <= 1'b0;
                end
            end
        end
    end
endmodule

module tb_fwe_qsfp_100g;
    logic ui_clk  = 1'b0;
    logic gt_clk  = 1'b0;
    logic fr_clk  = 1'b0;
    logic aresetn = 1'b0;

    always #1.500 ui_clk = ~ui_clk;
    always #1.280 gt_clk = ~gt_clk;
    always #6.400 fr_clk = ~fr_clk;

    tri1 c1_scl, c1_sda, c1_modsel, c1_reset, c1_lpmode;
    tri1 c2_scl, c2_sda, c2_modsel, c2_reset, c2_lpmode;

    wire [255:0] c1_tx_d, c1_rx_d, c2_tx_d, c2_rx_d;
    wire [23:0]  c1_tx_h, c1_rx_h, c2_tx_h, c2_rx_h;
    wire [3:0]   c1_slip, c2_slip;
    wire         c1_gt_rst, c2_gt_rst;
    logic        inj_1to2_arm = 1'b0, inj_2to1_arm = 1'b0;
    wire         inj_1to2_fired, inj_2to1_fired;

    tb_fiber_channel #(
        .PERM0(2), .PERM1(0), .PERM2(3), .PERM3(1),
        .POL_INV(4'b1010),
        .SKEW0(0), .SKEW1(3), .SKEW2(1), .SKEW3(5)
    ) u_ch_1to2 (
        .clk(gt_clk), .tx_data(c1_tx_d), .tx_hdr(c1_tx_h), .rx_slip(c2_slip),
        .inject_data_err_arm(inj_1to2_arm), .inject_data_err_fired(inj_1to2_fired),
        .rx_data(c2_rx_d), .rx_hdr(c2_rx_h)
    );

    tb_fiber_channel #(
        .PERM0(3), .PERM1(2), .PERM2(1), .PERM3(0),
        .POL_INV(4'b0101),
        .SKEW0(4), .SKEW1(0), .SKEW2(2), .SKEW3(1)
    ) u_ch_2to1 (
        .clk(gt_clk), .tx_data(c2_tx_d), .tx_hdr(c2_tx_h), .rx_slip(c1_slip),
        .inject_data_err_arm(inj_2to1_arm), .inject_data_err_fired(inj_2to1_fired),
        .rx_data(c1_rx_d), .rx_hdr(c1_rx_h)
    );

    logic [11:0] c1_awaddr = 12'd0, c1_araddr = 12'd0;
    logic        c1_awvalid = 1'b0, c1_wvalid = 1'b0, c1_bready = 1'b1, c1_arvalid = 1'b0, c1_rready = 1'b1;
    logic [31:0] c1_wdata = 32'd0;
    wire         c1_awready, c1_wready, c1_bvalid, c1_arready, c1_rvalid;
    wire  [31:0] c1_rdata;

    logic [11:0] c2_araddr = 12'd0, c2_awaddr = 12'd0;
    logic        c2_arvalid = 1'b0, c2_rready = 1'b1, c2_awvalid = 1'b0, c2_wvalid = 1'b0, c2_bready = 1'b1;
    logic [31:0] c2_wdata = 32'd0;
    wire         c2_awready, c2_wready, c2_bvalid, c2_arready, c2_rvalid;
    wire  [31:0] c2_rdata;

    // Card #1 & Card #2 256-bit m_axi wires
    wire [31:0]  c1_m_awaddr, c1_m_araddr, c2_m_awaddr, c2_m_araddr;
    wire [7:0]   c1_m_awlen,  c1_m_arlen,  c2_m_awlen,  c2_m_arlen;
    wire         c1_m_awvalid, c1_m_awready, c1_m_wlast, c1_m_wvalid, c1_m_wready;
    wire [255:0] c1_m_wdata, c1_m_rdata, c2_m_wdata, c2_m_rdata;
    wire [31:0]  c1_m_wstrb, c2_m_wstrb;
    wire [1:0]   c1_m_bresp, c1_m_rresp, c2_m_bresp, c2_m_rresp;
    wire         c1_m_bvalid, c1_m_bready, c1_m_arvalid, c1_m_arready, c1_m_rlast, c1_m_rvalid, c1_m_rready;
    wire         c2_m_awvalid, c2_m_awready, c2_m_wlast, c2_m_wvalid, c2_m_wready;
    wire         c2_m_bvalid, c2_m_bready, c2_m_arvalid, c2_m_arready, c2_m_rlast, c2_m_rvalid, c2_m_rready;

    // Card #2 32-bit m_axil wires -> behavioral Card #2 FWE1 engine CSR responder (0x6000..0x7FFF)
    wire [31:0]  c2_ml_awaddr, c2_ml_wdata, c2_ml_araddr;
    wire         c2_ml_awvalid, c2_ml_wvalid, c2_ml_bready, c2_ml_arvalid, c2_ml_rready;
    logic        c2_ml_awready = 1'b0, c2_ml_wready = 1'b0, c2_ml_bvalid = 1'b0, c2_ml_arready = 1'b0, c2_ml_rvalid = 1'b0;
    logic [31:0] c2_ml_rdata = 32'd0;
    logic [31:0] c2_fwe_q_base_q  = 32'd0;
    logic [31:0] c2_fwe_q_count_q = 32'd0;
    logic [31:0] c2_q_start_cnt_q = 32'd0;

    logic        c2_ml_aw_lat = 1'b0, c2_ml_w_lat = 1'b0;
    logic [31:0] c2_ml_aw_q = 32'd0, c2_ml_w_q = 32'd0;
    always_ff @(posedge ui_clk) begin
        if (!aresetn) begin
            c2_ml_awready    <= 1'b0;
            c2_ml_wready     <= 1'b0;
            c2_ml_bvalid     <= 1'b0;
            c2_ml_arready    <= 1'b0;
            c2_ml_rvalid     <= 1'b0;
            c2_ml_aw_lat     <= 1'b0;
            c2_ml_w_lat      <= 1'b0;
            c2_fwe_q_base_q  <= 32'd0;
            c2_fwe_q_count_q <= 32'd0;
            c2_q_start_cnt_q <= 32'd0;
        end else begin
            c2_ml_awready <= 1'b0;
            c2_ml_wready  <= 1'b0;
            c2_ml_arready <= 1'b0;
            if (c2_ml_awvalid && !c2_ml_aw_lat && !c2_ml_bvalid) begin
                c2_ml_awready <= 1'b1;
                c2_ml_aw_lat  <= 1'b1;
                c2_ml_aw_q    <= c2_ml_awaddr;
            end
            if (c2_ml_wvalid && !c2_ml_w_lat && !c2_ml_bvalid) begin
                c2_ml_wready <= 1'b1;
                c2_ml_w_lat  <= 1'b1;
                c2_ml_w_q    <= c2_ml_wdata;
            end
            if (c2_ml_aw_lat && c2_ml_w_lat) begin
                c2_ml_aw_lat <= 1'b0;
                c2_ml_w_lat  <= 1'b0;
                c2_ml_bvalid <= 1'b1;
                case (c2_ml_aw_q[15:0])
                    16'h6044: c2_fwe_q_base_q  <= c2_ml_w_q;
                    16'h6048: c2_fwe_q_count_q <= c2_ml_w_q;
                    16'h604C: if (c2_ml_w_q[0]) c2_q_start_cnt_q <= c2_q_start_cnt_q + 32'd1;
                    default: ;
                endcase
            end else if (c2_ml_bvalid && c2_ml_bready) begin
                c2_ml_bvalid <= 1'b0;
            end

            if (c2_ml_arvalid && !c2_ml_rvalid) begin
                c2_ml_arready <= 1'b1;
                c2_ml_rvalid  <= 1'b1;
                case (c2_ml_araddr[15:0])
                    16'h6000: c2_ml_rdata <= 32'h4657_4531; // "FWE1"
                    16'h603C: c2_ml_rdata <= 32'h0800_0004; // PARAMS2: 2048 KiB URAM, K_MAX=4
                    16'h6040: c2_ml_rdata <= 32'h0001_0200; // Q_PARAMS: depth=512
                    16'h6044: c2_ml_rdata <= c2_fwe_q_base_q;
                    16'h6048: c2_ml_rdata <= c2_fwe_q_count_q;
                    16'h6050: c2_ml_rdata <= (c2_q_start_cnt_q << 16) | 32'h0000_0002; // Q_STATUS DONE
                    default:  c2_ml_rdata <= 32'h0000_0000;
                endcase
            end else if (c2_ml_rvalid && c2_ml_rready) begin
                c2_ml_rvalid <= 1'b0;
            end
        end
    end

    tb_axi256_mem u_mem_c1 (
        .clk(ui_clk), .aresetn(aresetn),
        .s_axi_awaddr(c1_m_awaddr), .s_axi_awlen(c1_m_awlen), .s_axi_awvalid(c1_m_awvalid), .s_axi_awready(c1_m_awready),
        .s_axi_wdata(c1_m_wdata), .s_axi_wstrb(c1_m_wstrb), .s_axi_wlast(c1_m_wlast), .s_axi_wvalid(c1_m_wvalid), .s_axi_wready(c1_m_wready),
        .s_axi_bresp(c1_m_bresp), .s_axi_bvalid(c1_m_bvalid), .s_axi_bready(c1_m_bready),
        .s_axi_araddr(c1_m_araddr), .s_axi_arlen(c1_m_arlen), .s_axi_arvalid(c1_m_arvalid), .s_axi_arready(c1_m_arready),
        .s_axi_rdata(c1_m_rdata), .s_axi_rresp(c1_m_rresp), .s_axi_rlast(c1_m_rlast), .s_axi_rvalid(c1_m_rvalid), .s_axi_rready(c1_m_rready)
    );

    tb_axi256_mem u_mem_c2 (
        .clk(ui_clk), .aresetn(aresetn),
        .s_axi_awaddr(c2_m_awaddr), .s_axi_awlen(c2_m_awlen), .s_axi_awvalid(c2_m_awvalid), .s_axi_awready(c2_m_awready),
        .s_axi_wdata(c2_m_wdata), .s_axi_wstrb(c2_m_wstrb), .s_axi_wlast(c2_m_wlast), .s_axi_wvalid(c2_m_wvalid), .s_axi_wready(c2_m_wready),
        .s_axi_bresp(c2_m_bresp), .s_axi_bvalid(c2_m_bvalid), .s_axi_bready(c2_m_bready),
        .s_axi_araddr(c2_m_araddr), .s_axi_arlen(c2_m_arlen), .s_axi_arvalid(c2_m_arvalid), .s_axi_arready(c2_m_arready),
        .s_axi_rdata(c2_m_rdata), .s_axi_rresp(c2_m_rresp), .s_axi_rlast(c2_m_rlast), .s_axi_rvalid(c2_m_rvalid), .s_axi_rready(c2_m_rready)
    );

    fwe_qsfp_100g #(.SIM_FAST_I2C(1), .SIM_BYPASS_GT(1), .SIM_FAST_RETRY(1)) u_card1 (
        .clk(ui_clk), .aresetn(aresetn), .ddr4_calib_done(1'b1), .mig_dbg({8'hA5, 31'd0, 1'b1}),
        .qsfp_refclk_p(fr_clk), .qsfp_refclk_n(~fr_clk),
        .qsfp_gtrefclk00_out(), .freerun_clk_out(),
        .tx_usrclk2(gt_clk), .rx_usrclk2(gt_clk),
        .gt_userclk_tx_reset_out(), .gt_userclk_rx_reset_out(), .gt_reset_all_out(c1_gt_rst),
        .qpll0lock_in(~c1_gt_rst), .tx_reset_done_in(~c1_gt_rst), .rx_reset_done_in(~c1_gt_rst),
        .rx_cdr_stable_in(~c1_gt_rst), .gtpowergood_in(4'hF), .rxcdrlock_in({4{~c1_gt_rst}}),
        .txpmaresetdone_in({4{~c1_gt_rst}}), .rxpmaresetdone_in({4{~c1_gt_rst}}),
        .txprgdivresetdone_in({4{~c1_gt_rst}}), .rxprgdivresetdone_in({4{~c1_gt_rst}}),
        .gt_loopback_out(), .gt_txpolarity_out(), .gt_rxpolarity_out(),
        .gt_rxgearboxslip_out(c1_slip), .gt_txsequence_out(),
        .gt_txheader_out(c1_tx_h), .gt_userdata_tx_out(c1_tx_d),
        .gt_userdata_rx_in(c1_rx_d), .gt_rxheader_in(c1_rx_h),
        .gt_rxdatavalid_in(8'hFF), .gt_rxheadervalid_in(8'hFF),
        .vio_probe_in0(), .vio_probe_in1(), .vio_probe_in2(), .vio_probe_in3(), .vio_probe_in4(),
        .vio_probe_in5(), .vio_probe_in6(), .vio_probe_in7(), .vio_probe_in8(), .vio_probe_in9(),
        .vio_probe_out0(32'd0),
        .qsfp_scl_io(c1_scl), .qsfp_sda_io(c1_sda), .qsfp_mod_sel_l_io(c1_modsel),
        .qsfp_reset_l_io(c1_reset), .qsfp_lp_mode_io(c1_lpmode),
        .qsfp_interrupt_l(1'b1), .qsfp_mod_prsn_l(1'b0),
        .s_axil_awaddr(c1_awaddr), .s_axil_awvalid(c1_awvalid), .s_axil_awready(c1_awready),
        .s_axil_wdata(c1_wdata), .s_axil_wstrb(4'hF), .s_axil_wvalid(c1_wvalid), .s_axil_wready(c1_wready),
        .s_axil_bresp(), .s_axil_bvalid(c1_bvalid), .s_axil_bready(c1_bready),
        .s_axil_araddr(c1_araddr), .s_axil_arvalid(c1_arvalid), .s_axil_arready(c1_arready),
        .s_axil_rdata(c1_rdata), .s_axil_rresp(), .s_axil_rvalid(c1_rvalid), .s_axil_rready(c1_rready),
        .m_axi_awaddr(c1_m_awaddr), .m_axi_awlen(c1_m_awlen), .m_axi_awsize(), .m_axi_awburst(),
        .m_axi_awcache(), .m_axi_awprot(), .m_axi_awvalid(c1_m_awvalid), .m_axi_awready(c1_m_awready),
        .m_axi_wdata(c1_m_wdata), .m_axi_wstrb(c1_m_wstrb), .m_axi_wlast(c1_m_wlast),
        .m_axi_wvalid(c1_m_wvalid), .m_axi_wready(c1_m_wready),
        .m_axi_bresp(c1_m_bresp), .m_axi_bvalid(c1_m_bvalid), .m_axi_bready(c1_m_bready),
        .m_axi_araddr(c1_m_araddr), .m_axi_arlen(c1_m_arlen), .m_axi_arsize(), .m_axi_arburst(),
        .m_axi_arcache(), .m_axi_arprot(), .m_axi_arvalid(c1_m_arvalid), .m_axi_arready(c1_m_arready),
        .m_axi_rdata(c1_m_rdata), .m_axi_rresp(c1_m_rresp), .m_axi_rlast(c1_m_rlast),
        .m_axi_rvalid(c1_m_rvalid), .m_axi_rready(c1_m_rready),
        .m_axil_awaddr(), .m_axil_awprot(), .m_axil_awvalid(), .m_axil_awready(1'b1),
        .m_axil_wdata(), .m_axil_wstrb(), .m_axil_wvalid(), .m_axil_wready(1'b1),
        .m_axil_bresp(2'b00), .m_axil_bvalid(1'b0), .m_axil_bready(),
        .m_axil_araddr(), .m_axil_arprot(), .m_axil_arvalid(), .m_axil_arready(1'b1),
        .m_axil_rdata(32'd0), .m_axil_rresp(2'b00), .m_axil_rvalid(1'b0), .m_axil_rready()
    );

    fwe_qsfp_100g #(.SIM_FAST_I2C(1), .SIM_BYPASS_GT(1), .SIM_FAST_RETRY(1)) u_card2 (
        .clk(ui_clk), .aresetn(aresetn), .ddr4_calib_done(1'b1), .mig_dbg({8'hA5, 31'd0, 1'b1}),
        .qsfp_refclk_p(fr_clk), .qsfp_refclk_n(~fr_clk),
        .qsfp_gtrefclk00_out(), .freerun_clk_out(),
        .tx_usrclk2(gt_clk), .rx_usrclk2(gt_clk),
        .gt_userclk_tx_reset_out(), .gt_userclk_rx_reset_out(), .gt_reset_all_out(c2_gt_rst),
        .qpll0lock_in(~c2_gt_rst), .tx_reset_done_in(~c2_gt_rst), .rx_reset_done_in(~c2_gt_rst),
        .rx_cdr_stable_in(~c2_gt_rst), .gtpowergood_in(4'hF), .rxcdrlock_in({4{~c2_gt_rst}}),
        .txpmaresetdone_in({4{~c2_gt_rst}}), .rxpmaresetdone_in({4{~c2_gt_rst}}),
        .txprgdivresetdone_in({4{~c2_gt_rst}}), .rxprgdivresetdone_in({4{~c2_gt_rst}}),
        .gt_loopback_out(), .gt_txpolarity_out(), .gt_rxpolarity_out(),
        .gt_rxgearboxslip_out(c2_slip), .gt_txsequence_out(),
        .gt_txheader_out(c2_tx_h), .gt_userdata_tx_out(c2_tx_d),
        .gt_userdata_rx_in(c2_rx_d), .gt_rxheader_in(c2_rx_h),
        .gt_rxdatavalid_in(8'hFF), .gt_rxheadervalid_in(8'hFF),
        .vio_probe_in0(), .vio_probe_in1(), .vio_probe_in2(), .vio_probe_in3(), .vio_probe_in4(),
        .vio_probe_in5(), .vio_probe_in6(), .vio_probe_in7(), .vio_probe_in8(), .vio_probe_in9(),
        .vio_probe_out0(32'd0),
        .qsfp_scl_io(c2_scl), .qsfp_sda_io(c2_sda), .qsfp_mod_sel_l_io(c2_modsel),
        .qsfp_reset_l_io(c2_reset), .qsfp_lp_mode_io(c2_lpmode),
        .qsfp_interrupt_l(1'b1), .qsfp_mod_prsn_l(1'b0),
        .s_axil_awaddr(c2_awaddr), .s_axil_awvalid(c2_awvalid), .s_axil_awready(c2_awready),
        .s_axil_wdata(c2_wdata), .s_axil_wstrb(4'hF), .s_axil_wvalid(c2_wvalid), .s_axil_wready(c2_wready),
        .s_axil_bresp(), .s_axil_bvalid(c2_bvalid), .s_axil_bready(c2_bready),
        .s_axil_araddr(c2_araddr), .s_axil_arvalid(c2_arvalid), .s_axil_arready(c2_arready),
        .s_axil_rdata(c2_rdata), .s_axil_rresp(), .s_axil_rvalid(c2_rvalid), .s_axil_rready(c2_rready),
        .m_axi_awaddr(c2_m_awaddr), .m_axi_awlen(c2_m_awlen), .m_axi_awsize(), .m_axi_awburst(),
        .m_axi_awcache(), .m_axi_awprot(), .m_axi_awvalid(c2_m_awvalid), .m_axi_awready(c2_m_awready),
        .m_axi_wdata(c2_m_wdata), .m_axi_wstrb(c2_m_wstrb), .m_axi_wlast(c2_m_wlast),
        .m_axi_wvalid(c2_m_wvalid), .m_axi_wready(c2_m_wready),
        .m_axi_bresp(c2_m_bresp), .m_axi_bvalid(c2_m_bvalid), .m_axi_bready(c2_m_bready),
        .m_axi_araddr(c2_m_araddr), .m_axi_arlen(c2_m_arlen), .m_axi_arsize(), .m_axi_arburst(),
        .m_axi_arcache(), .m_axi_arprot(), .m_axi_arvalid(c2_m_arvalid), .m_axi_arready(c2_m_arready),
        .m_axi_rdata(c2_m_rdata), .m_axi_rresp(c2_m_rresp), .m_axi_rlast(c2_m_rlast),
        .m_axi_rvalid(c2_m_rvalid), .m_axi_rready(c2_m_rready),
        .m_axil_awaddr(c2_ml_awaddr), .m_axil_awprot(), .m_axil_awvalid(c2_ml_awvalid), .m_axil_awready(c2_ml_awready),
        .m_axil_wdata(c2_ml_wdata), .m_axil_wstrb(), .m_axil_wvalid(c2_ml_wvalid), .m_axil_wready(c2_ml_wready),
        .m_axil_bresp(2'b00), .m_axil_bvalid(c2_ml_bvalid), .m_axil_bready(c2_ml_bready),
        .m_axil_araddr(c2_ml_araddr), .m_axil_arprot(), .m_axil_arvalid(c2_ml_arvalid), .m_axil_arready(c2_ml_arready),
        .m_axil_rdata(c2_ml_rdata), .m_axil_rresp(2'b00), .m_axil_rvalid(c2_ml_rvalid), .m_axil_rready(c2_ml_rready)
    );

    task automatic c1_read(input logic [11:0] addr, output logic [31:0] val);
        @(posedge ui_clk);
        c1_araddr  <= addr;
        c1_arvalid <= 1'b1;
        do @(posedge ui_clk); while (!c1_arready);
        c1_arvalid <= 1'b0;
        while (!c1_rvalid) @(posedge ui_clk);
        val = c1_rdata;
    endtask

    task automatic c1_write(input logic [11:0] addr, input logic [31:0] val);
        @(posedge ui_clk);
        c1_awaddr  <= addr;
        c1_wdata   <= val;
        c1_awvalid <= 1'b1;
        c1_wvalid  <= 1'b1;
        fork
            begin do @(posedge ui_clk); while (!c1_awready); c1_awvalid <= 1'b0; end
            begin do @(posedge ui_clk); while (!c1_wready);  c1_wvalid  <= 1'b0; end
        join
        while (!c1_bvalid) @(posedge ui_clk);
    endtask

    task automatic c2_read(input logic [11:0] addr, output logic [31:0] val);
        @(posedge ui_clk);
        c2_araddr  <= addr;
        c2_arvalid <= 1'b1;
        do @(posedge ui_clk); while (!c2_arready);
        c2_arvalid <= 1'b0;
        while (!c2_rvalid) @(posedge ui_clk);
        val = c2_rdata;
    endtask

    task automatic c2_write(input logic [11:0] addr, input logic [31:0] val);
        @(posedge ui_clk);
        c2_awaddr  <= addr;
        c2_wdata   <= val;
        c2_awvalid <= 1'b1;
        c2_wvalid  <= 1'b1;
        fork
            begin do @(posedge ui_clk); while (!c2_awready); c2_awvalid <= 1'b0; end
            begin do @(posedge ui_clk); while (!c2_wready);  c2_wvalid  <= 1'b0; end
        join
        while (!c2_bvalid) @(posedge ui_clk);
    endtask

    task automatic rem_wait_idle(output logic [31:0] st_out);
        int polls;
        polls = 0;
        do begin
            repeat (10) @(posedge ui_clk);
            c1_read(12'h074, st_out);
            polls++;
        end while ((st_out[0] == 1'b1) && polls < 1000);
        if (st_out[0] == 1'b1) $fatal(1, "Remote bridge command timed out in sim: status=0x%08x", st_out);
    endtask

    task automatic rem_axil_read(input logic [31:0] rem_addr, output logic [31:0] rdata, output logic [31:0] st);
        c1_write(12'h060, rem_addr);
        c1_write(12'h070, 32'h8000_0003); // REM_OP_AXIL_READ
        rem_wait_idle(st);
        c1_read(12'h06C, rdata);
    endtask

    task automatic rem_axil_write(input logic [31:0] rem_addr, input logic [31:0] wdata, output logic [31:0] st);
        c1_write(12'h060, rem_addr);
        c1_write(12'h068, wdata);
        c1_write(12'h070, 32'h8000_0004); // REM_OP_AXIL_WRITE
        rem_wait_idle(st);
    endtask

    logic [31:0] v, lmap, errs, bstat, cyc, pongs, gpin, rst_ctrl1, rst_ctrl2, rem_st, rem_rd;
    int wait_iters;

    logic        c1_iprog_seen      = 1'b0;
    logic [31:0] c1_wbstar_at_iprog = 32'hDEAD_BEEF;

    initial begin
        #100ns;
        u_card1.g_icap.u_icape3.SIM_CONFIGE3_INST.bootsts_reg[0] = 32'h1234_A505;
        u_card2.g_icap.u_icape3.SIM_CONFIGE3_INST.bootsts_reg[0] = 32'h0000_0105;
    end

    always @(negedge u_card1.g_icap.u_icape3.SIM_CONFIGE3_INST.iprog_b_0) begin
        c1_iprog_seen      <= 1'b1;
        c1_wbstar_at_iprog <= u_card1.g_icap.u_icape3.SIM_CONFIGE3_INST.wbstar_reg[0];
        $display("ICAPE3_SIM_IPROG_FIRED at %0t: wbstar_reg=0x%08x", $time,
                 u_card1.g_icap.u_icape3.SIM_CONFIGE3_INST.wbstar_reg[0]);
    end

    initial begin
        repeat (20) @(posedge ui_clk);
        aresetn = 1'b1;

        c1_read(12'h000, v);
        assert (v == 32'h5153_4650) else $fatal(1, "Bad CORE_ID 0x%08x", v);
        c1_read(12'h058, v);
        assert (v == 32'h5242_0001) else $fatal(1, "Bad REM_BRIDGE_CAP 0x%08x", v);

        // Wait past glbl.GSR startup release (SIM_CONFIGE3 holds GSR during power-up) + 3 freerun_clk CDC stages.
        wait (glbl.GSR === 1'b0);
        repeat (60) @(posedge ui_clk);
        c1_read(12'h004, rst_ctrl1);
        c2_read(12'h004, rst_ctrl2);
        assert (rst_ctrl1 == 32'h0002_0005 && rst_ctrl2 == 32'h0002_0005)
            else $fatal(1, "Unexpected reset CTRL: c1=0x%08x c2=0x%08x", rst_ctrl1, rst_ctrl2);

        // Enable auto-polarity (CTRL[17]=0) in this testbench because u_ch_1to2/u_ch_2to1 inject POL_INV=1010/0101
        c1_write(12'h004, 32'h0000_0005);
        c2_write(12'h004, 32'h0000_0005);

        wait_iters = 0;
        do begin
            repeat (100) @(posedge ui_clk);
            c1_read(12'h008, v);
            wait_iters++;
        end while (((v & 32'h03FF_F000) != 32'h03FF_F000) && wait_iters < 400);

        $display("LINK_STATUS_C1 = 0x%08x after %0d polls (lp_mode=%0b)", v, wait_iters, c1_lpmode);
        assert ((v & 32'h03FF_F000) == 32'h03FF_F000) else $fatal(1, "Link failed to align: 0x%08x", v);
        assert (c1_lpmode === 1'b0 && c2_lpmode === 1'b0) else $fatal(1, "LP_MODE not driven 0!");

        c1_read(12'h010, lmap);
        $display("C1_LANE_MAP = 0x%08x (rem_mig=0x%04x spread=%0d pol=0x%01x lids=0x%02x)",
                 lmap, lmap[31:16], lmap[15:12], lmap[11:8], lmap[7:0]);
        assert (lmap[7:0]   == {2'd0, 2'd1, 2'd2, 2'd3}) else $fatal(1, "Unexpected C1 phys lids 0x%02x", lmap[7:0]);
        assert (lmap[11:8]  == 4'b0101) else $fatal(1, "Unexpected C1 auto-pol 0x%x", lmap[11:8]);
        assert (lmap[31:16] == 16'hA501) else $fatal(1, "Unexpected remote MIG status 0x%04x", lmap[31:16]);

        // Freeze auto-polarity now that lanes are locked
        c1_write(12'h004, 32'h0002_0005);
        c2_write(12'h004, 32'h0002_0005);

        // Verify open-drain GPIO bit-bang register (0x034 / 0x038)
        c1_write(12'h034, 32'h0000_0035);
        repeat (40) @(posedge ui_clk);
        c1_read(12'h038, gpin);
        assert (c1_scl === 1'b0 && c1_sda === 1'b0 && gpin[6:5] == 2'b00) else $fatal(1, "GPIO bit-bang low failed: gpin=0x%02x", gpin);
        c1_write(12'h034, 32'h0000_0005);
        repeat (40) @(posedge ui_clk);
        c1_read(12'h038, gpin);
        assert (c1_scl === 1'b1 && c1_sda === 1'b1 && gpin[6:5] == 2'b11) else $fatal(1, "GPIO bit-bang high failed: gpin=0x%02x", gpin);

        // Clear lock counters and run 64-packet x 512 B PING <-> PONG burst
        c1_write(12'h004, 32'h0002_0045);
        c1_write(12'h004, 32'h0002_0005);
        c1_write(12'h024, 32'd64);
        c1_write(12'h020, 32'h8001_0010);

        wait_iters = 0;
        do begin
            repeat (50) @(posedge ui_clk);
            c1_read(12'h028, bstat);
            wait_iters++;
        end while ((bstat[1] == 1'b0) && wait_iters < 400);

        c1_read(12'h014, errs);
        c1_read(12'h02C, cyc);
        c1_read(12'h030, pongs);
        $display("PING_PONG_64x512B: bstat=0x%08x rtt_cyc=%0d total_cyc=%0d pongs=%0d errs=0x%08x",
                 bstat, bstat[31:16], cyc, pongs, errs);
        assert (bstat[1] == 1'b1 && bstat[15:2] == 14'd0) else $fatal(1, "Bench failed: 0x%08x", bstat);
        assert (pongs == 32'd64 && errs == 32'd0)         else $fatal(1, "PONG/ERR mismatch: pongs=%0d errs=0x%08x", pongs, errs);

        // Verify BAR0 USER FIFO packet C1 -> C2
        for (int w = 0; w < 8; w++) c1_write(12'h080 + w*4, 32'hCAFE_0000 + w);
        c1_write(12'h0A0, {16'd1, 13'd0, 3'b111});
        repeat (200) @(posedge ui_clk);
        c2_read(12'h0E0, v);
        assert (v[0] == 1'b0 && v[25:16] == 10'd1) else $fatal(1, "C2 USER RX FIFO empty: 0x%08x", v);
        c2_write(12'h0E0, 32'h1);
        for (int w = 0; w < 8; w++) begin
            c2_read(12'h0C0 + w*4, v);
            assert (v == 32'hCAFE_0000 + w) else $fatal(1, "C2 USER word %0d mismatch: 0x%08x", w, v);
        end

        // =========================================================================
        // M9 Remote Worker Bridge Verification (Clean + Bit-Error Injection + Guards)
        // =========================================================================
        // 1) Remote AXI-Lite reads of Card #2 internal fwe_qsfp_0 (0x5000..0x5058) and external fwe_0 (0x6000..0x6040)
        rem_axil_read(32'h0000_5000, rem_rd, rem_st);
        assert (rem_st[1] == 1'b1 && rem_st[5:2] == 4'd0 && rem_rd == 32'h5153_4650)
            else $fatal(1, "Remote CORE_ID failed: st=0x%08x rd=0x%08x", rem_st, rem_rd);

        rem_axil_read(32'h0000_5050, rem_rd, rem_st);
        assert (rem_st[1] == 1'b1 && rem_rd == 32'h0000_0105)
            else $fatal(1, "Remote BOOTSTS failed: st=0x%08x rd=0x%08x", rem_st, rem_rd);

        rem_axil_read(32'h0000_6000, rem_rd, rem_st);
        assert (rem_st[1] == 1'b1 && rem_rd == 32'h4657_4531)
            else $fatal(1, "Remote FWE1 ID failed: st=0x%08x rd=0x%08x", rem_st, rem_rd);

        rem_axil_read(32'h0000_603C, rem_rd, rem_st);
        assert (rem_st[1] == 1'b1 && rem_rd == 32'h0800_0004)
            else $fatal(1, "Remote PARAMS2 failed: st=0x%08x rd=0x%08x", rem_st, rem_rd);

        // 2) Guard check: remote AXI-Lite access to 0x4000 (MIG reset!) must be rejected with err_rem_axi=1 (DECERR)
        rem_axil_write(32'h0000_4000, 32'h0000_0001, rem_st);
        assert (rem_st[4] == 1'b1 && rem_st[1] == 1'b0)
            else $fatal(1, "Expected remote 0x4000 guard rejection, got st=0x%08x", rem_st);

        // 3) Guard check: unaligned / out-of-window AXI4 length/address & AXI-Lite [31:16]!=0 / 0x54xx alias
        c1_write(12'h05C, 32'h8020_0000); // past 2 MiB URAM!
        c1_write(12'h060, 32'h0000_0000);
        c1_write(12'h064, 32'h0000_1000);
        c1_write(12'h070, 32'h8000_0001);
        rem_wait_idle(rem_st);
        assert (rem_st[5] == 1'b1 && rem_st[1] == 1'b0)
            else $fatal(1, "Expected local window overflow err_align=1, got st=0x%08x", rem_st);

        // Exact upper-boundary checks (DDR4 end == 0x8000_0000 and URAM end == 0x8020_0000 must NOT trip err_align;
        // DDR4 end == 0x8000_0020 and URAM end == 0x8020_0020 MUST trip err_align!)
        c1_write(12'h05C, 32'h7FFF_FFE0);
        c1_write(12'h060, 32'h801F_FFE0);
        c1_write(12'h064, 32'h0000_0040); // overflows both by 32 B!
        c1_write(12'h070, 32'h8000_0001);
        rem_wait_idle(rem_st);
        assert (rem_st[5] == 1'b1 && rem_st[1] == 1'b0)
            else $fatal(1, "Expected +32B boundary overflow err_align=1, got st=0x%08x", rem_st);

        rem_axil_read(32'h8000_6000, rem_rd, rem_st);
        assert (rem_st[5] == 1'b1 && rem_st[1] == 1'b0)
            else $fatal(1, "Expected AXIL [31:16]!=0 err_align=1, got st=0x%08x", rem_st);

        rem_axil_write(32'h0000_5440, 32'h0040_0000, rem_st);
        assert (rem_st[4] == 1'b1 && rem_st[1] == 1'b0)
            else $fatal(1, "Expected AXIL 0x5440 alias rejection err_rem_axi=1, got st=0x%08x", rem_st);

        // 3b) In-flight REM_OP_ABORT_CLR stress during a multi-chunk 10 KiB write: verify REM_STATUS_BUSY
        //     drains cleanly without deadlocking m_axi or corrupting the subsequent transfer!
        c1_write(12'h05C, 32'h0000_0E00);
        c1_write(12'h060, 32'h8019_8600);
        c1_write(12'h064, 32'd10240);
        c1_write(12'h070, 32'h8000_0001); // Start 10 KiB write
        repeat (45) @(posedge ui_clk);    // Mid-burst / mid-TX!
        c1_write(12'h070, 32'h0000_0007); // REM_OP_ABORT_CLR
        rem_wait_idle(rem_st);
        assert (rem_st[0] == 1'b0 && rem_st[1] == 1'b0 && rem_st[5:2] == 4'd0)
            else $fatal(1, "Expected clean idle status after REM_OP_ABORT_CLR drain, got 0x%08x", rem_st);

        // 4) Multi-chunk 4 KiB-boundary-crossing REMOTE_AXI_WRITE (10 KiB = 320 beats, starting at unaligned
        //    page offset 0x0000_0E00 on C1 -> 0x8019_8600 on C2) WITH IN-FLIGHT FIBER BIT-ERROR INJECTION!
        for (int b = 0; b < 320; b++) begin
            u_mem_c1.ddr_mem[(32'h0E00 >> 5) + b] = {
                32'hA500_0000 + b, 32'hB600_0000 + b, 32'hC700_0000 + b, 32'hD800_0000 + b,
                32'hE900_0000 + b, 32'hFA00_0000 + b, 32'h1234_0000 + b, 32'h5678_0000 + b
            };
        end
        // Arm a 1-shot fiber bit error on C1->C2 so one PKT_REM_AXI_WR_REQ frame fails CRC on Card #2!
        @(posedge gt_clk); inj_1to2_arm <= 1'b1;
        @(posedge gt_clk); inj_1to2_arm <= 1'b0;

        c1_write(12'h05C, 32'h0000_0E00); // C1 local DDR4 (16 beats before 0x1000 boundary!)
        c1_write(12'h060, 32'h8019_8600); // C2 remote URAM (80 beats before 0x8019_9000 boundary!)
        c1_write(12'h064, 32'd10240);     // 320 beats = 10 KiB across multiple 4 KiB boundaries
        c1_write(12'h070, 32'h8000_0001); // REM_OP_AXI_WRITE
        rem_wait_idle(rem_st);
        c1_read(12'h078, cyc);
        $display("REM_AXI_WRITE_10KB_WITH_ERR: status=0x%08x retries=%0d cyc=%0d",
                 rem_st, rem_st[15:8], cyc);
        assert (rem_st[1] == 1'b1 && rem_st[5:2] == 4'd0)
            else $fatal(1, "REM_AXI_WRITE failed: 0x%08x", rem_st);
        assert (rem_st[15:8] >= 8'd1)
            else $fatal(1, "Expected >=1 hardware retry on C1->C2 bit error, got %0d", rem_st[15:8]);

        for (int b = 0; b < 320; b++) begin
            logic [255:0] got, exp;
            got = u_mem_c2.uram_mem[(32'h0600 >> 5) + b];
            exp = u_mem_c1.ddr_mem[(32'h0E00 >> 5) + b];
            if (got !== exp) begin
                $fatal(1, "C2 URAM beat %0d mismatch after retried write! got=0x%x exp=0x%x", b, got, exp);
            end
        end

        // 5) Multi-chunk 4 KiB-boundary-crossing REMOTE_AXI_READ (10 KiB = 320 beats from C2 URAM 0x8019_8600
        //    back into C1 URAM 0x8019_9200) WITH IN-FLIGHT RETURN-FIBER BIT-ERROR INJECTION!
        @(posedge gt_clk); inj_2to1_arm <= 1'b1;
        @(posedge gt_clk); inj_2to1_arm <= 1'b0;

        c1_write(12'h05C, 32'h8019_9200); // C1 local URAM destination
        c1_write(12'h060, 32'h8019_8600); // C2 remote URAM source
        c1_write(12'h064, 32'd10240);     // 10 KiB
        c1_write(12'h070, 32'h8000_0002); // REM_OP_AXI_READ
        rem_wait_idle(rem_st);
        c1_read(12'h078, cyc);
        $display("REM_AXI_READ_10KB_WITH_ERR: status=0x%08x retries=%0d cyc=%0d",
                 rem_st, rem_st[15:8], cyc);
        assert (rem_st[1] == 1'b1 && rem_st[5:2] == 4'd0)
            else $fatal(1, "REM_AXI_READ failed: 0x%08x", rem_st);
        assert (rem_st[15:8] >= 8'd1)
            else $fatal(1, "Expected >=1 hardware retry on C2->C1 bit error, got %0d", rem_st[15:8]);

        for (int b = 0; b < 320; b++) begin
            logic [255:0] got, exp;
            got = u_mem_c1.uram_mem[(32'h1200 >> 5) + b];
            exp = u_mem_c1.ddr_mem[(32'h0E00 >> 5) + b];
            if (got !== exp) begin
                $fatal(1, "C1 URAM beat %0d mismatch after retried read! got=0x%x exp=0x%x", b, got, exp);
            end
        end

        // 6) Non-idempotent REMOTE_AXIL_WRITE (Q_CTRL_START at 0x604C) WITH RETURN-ACK BIT-ERROR INJECTION:
        //    Must retry transparently AND Card #2 deduplicator must execute Q_CTRL_START EXACTLY ONCE!
        rem_axil_write(32'h0000_6044, 32'h8019_8000, rem_st);
        assert (rem_st[1] == 1'b1) else $fatal(1, "Q_BASE write failed: 0x%08x", rem_st);
        rem_axil_write(32'h0000_6048, 32'd2, rem_st);
        assert (rem_st[1] == 1'b1) else $fatal(1, "Q_COUNT write failed: 0x%08x", rem_st);

        @(posedge gt_clk); inj_2to1_arm <= 1'b1;
        @(posedge gt_clk); inj_2to1_arm <= 1'b0;

        rem_axil_write(32'h0000_604C, 32'h0000_0001, rem_st); // Q_CTRL_START!
        $display("REM_AXIL_Q_CTRL_DEDUP_TEST: status=0x%08x retries=%0d c2_q_start_cnt=%0d",
                 rem_st, rem_st[15:8], c2_q_start_cnt_q);
        assert (rem_st[1] == 1'b1 && rem_st[5:2] == 4'd0 && rem_st[15:8] == 8'd1)
            else $fatal(1, "Expected 1 retry on Q_CTRL_START ACK drop, got st=0x%08x", rem_st);
        assert (c2_q_start_cnt_q == 32'd1)
            else $fatal(1, "DEDUP FAILED! Q_CTRL_START executed %0d times (expected 1)!", c2_q_start_cnt_q);

        rem_axil_read(32'h0000_6050, rem_rd, rem_st);
        assert (rem_st[1] == 1'b1 && rem_rd == 32'h0001_0002)
            else $fatal(1, "Q_STATUS readback mismatch: 0x%08x", rem_rd);

        // =========================================================================
        // Verify ICAPE3 startup BOOTSTS readback + magic-unlocked IPROG hot-reload FSM
        // =========================================================================
        wait_iters = 0;
        do begin
            repeat (50) @(posedge ui_clk);
            c1_read(12'h04C, v);
            wait_iters++;
        end while ((v[3] == 1'b0) && wait_iters < 200);
        $display("C1_ICAP_STATUS = 0x%08x after %0d polls", v, wait_iters);
        assert (v[0] == 1'b1 && v[3] == 1'b1) else $fatal(1, "ICAPE3 avail/bootsts_valid not set: 0x%08x", v);
        assert (v[31:16] == 16'hA505) else $fatal(1, "ICAPE3 BOOTSTS[15:0] mismatch: got 0x%04x expected 0xA505", v[31:16]);
        c1_read(12'h050, v);
        assert (v == 32'h1234_A505) else $fatal(1, "ICAPE3 full BOOTSTS mismatch: got 0x%08x expected 0x1234A505", v);

        // 1) Guard check
        c1_write(12'h040, 32'h0040_0000);
        c1_write(12'h044, 32'hBAD0_0000);
        c1_write(12'h048, 32'h474F_8008);
        repeat (200) @(posedge ui_clk);
        c1_read(12'h04C, v);
        assert (v[5] == 1'b0 && v[6] == 1'b0 && !c1_iprog_seen) else $fatal(1, "Guard failed: status=0x%08x iprog=%0b", v, c1_iprog_seen);

        // 2) Cancel check
        c1_write(12'h044, 32'h4950_5247);
        c1_read(12'h04C, v);
        assert (v[4] == 1'b1) else $fatal(1, "Unlock bit did not set: 0x%08x", v);
        c1_write(12'h048, 32'h474F_8200);
        repeat (60) @(posedge ui_clk);
        c1_read(12'h04C, v);
        assert (v[4] == 1'b0 && v[5] == 1'b1 && !c1_iprog_seen) else $fatal(1, "Expected armed=1 unlocked=0: 0x%08x", v);
        c1_write(12'h048, 32'h0000_0000);
        repeat (100) @(posedge ui_clk);
        c1_read(12'h04C, v);
        assert (v[5] == 1'b0 && !c1_iprog_seen) else $fatal(1, "Cancel failed: status=0x%08x iprog=%0b", v, c1_iprog_seen);

        // 3) Real IPROG fire check
        c1_write(12'h040, 32'h0040_0000);
        c1_write(12'h044, 32'h4950_5247);
        c1_write(12'h048, 32'h474F_8010);

        wait_iters = 0;
        while (!c1_iprog_seen && wait_iters < 400) begin
            repeat (10) @(posedge ui_clk);
            wait_iters++;
        end

        $display("POST_IPROG_CHECK: polls=%0d iprog_seen=%0b wbstar_at_iprog=0x%08x",
                 wait_iters, c1_iprog_seen, c1_wbstar_at_iprog);
        assert (c1_iprog_seen) else $fatal(1, "ICAPE3 IPROG did not fire!");
        assert (c1_wbstar_at_iprog == 32'h0040_0000) else $fatal(1, "WBSTAR mismatch at IPROG: 0x%08x", c1_wbstar_at_iprog);

        $display("QSFP_100G_BENCH_ALL_PASS");
        $finish;
    end
endmodule
