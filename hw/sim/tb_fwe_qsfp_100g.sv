// SPDX-License-Identifier: GPL-3.0-or-later
// End-to-end xsim testbench for fwe_qsfp_100g (two cards back-to-back with 66-bit slip,
// lane permutation, P/N polarity inversion, inter-lane skew, open-drain GPIO bit-bang check,
// PING->PONG RTT burst, and BAR0 USER FIFO packets).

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
    output logic [255:0] rx_data,
    output logic [23:0]  rx_hdr
);
    localparam int PERM [0:3] = '{PERM0, PERM1, PERM2, PERM3};
    localparam int SKEW [0:3] = '{SKEW0, SKEW1, SKEW2, SKEW3};
    localparam int ISLP [0:3] = '{INIT_SLIP0, INIT_SLIP1, INIT_SLIP2, INIT_SLIP3};

    logic [65:0] skew_pipe [0:3][0:7];
    logic [65:0] prev_blk  [0:3];
    genvar gp;
    generate
        for (gp = 0; gp < 4; gp = gp + 1) begin : g_ch_lane
            logic [6:0] bit_off_q = 7'(ISLP[gp]);
            always_ff @(posedge clk) begin
                logic [65:0]  raw66, pol66, cur66, slipped66;
                logic [131:0] cat132;
                raw66 = {tx_data[PERM[gp]*64 +: 64], tx_hdr[PERM[gp]*6 +: 2]};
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

    tb_fiber_channel #(
        .PERM0(2), .PERM1(0), .PERM2(3), .PERM3(1),
        .POL_INV(4'b1010),
        .SKEW0(0), .SKEW1(3), .SKEW2(1), .SKEW3(5)
    ) u_ch_1to2 (
        .clk(gt_clk), .tx_data(c1_tx_d), .tx_hdr(c1_tx_h), .rx_slip(c2_slip), .rx_data(c2_rx_d), .rx_hdr(c2_rx_h)
    );

    tb_fiber_channel #(
        .PERM0(3), .PERM1(2), .PERM2(1), .PERM3(0),
        .POL_INV(4'b0101),
        .SKEW0(4), .SKEW1(0), .SKEW2(2), .SKEW3(1)
    ) u_ch_2to1 (
        .clk(gt_clk), .tx_data(c2_tx_d), .tx_hdr(c2_tx_h), .rx_slip(c1_slip), .rx_data(c1_rx_d), .rx_hdr(c1_rx_h)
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

    fwe_qsfp_100g #(.SIM_FAST_I2C(1), .SIM_BYPASS_GT(1)) u_card1 (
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
        .s_axil_rdata(c1_rdata), .s_axil_rresp(), .s_axil_rvalid(c1_rvalid), .s_axil_rready(c1_rready)
    );

    fwe_qsfp_100g #(.SIM_FAST_I2C(1), .SIM_BYPASS_GT(1)) u_card2 (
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
        .s_axil_rdata(c2_rdata), .s_axil_rresp(), .s_axil_rvalid(c2_rvalid), .s_axil_rready(c2_rready)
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

    logic [31:0] v, lmap, errs, bstat, cyc, pongs, gpin;
    int wait_iters;

    logic        c1_iprog_seen      = 1'b0;
    logic [31:0] c1_wbstar_at_iprog = 32'hDEAD_BEEF;

    initial begin
        #100ns;
        u_card1.g_icap.u_icape3.SIM_CONFIGE3_INST.bootsts_reg[0] = 32'h1234_A505;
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

        // Verify open-drain GPIO bit-bang register (0x034 / 0x038)
        c1_write(12'h034, 32'h0000_0035); // pull SCL=0, SDA=0, LP_MODE=0, MOD_SEL_L=0
        repeat (40) @(posedge ui_clk);
        c1_read(12'h038, gpin);
        assert (c1_scl === 1'b0 && c1_sda === 1'b0 && gpin[6:5] == 2'b00) else $fatal(1, "GPIO bit-bang low failed: gpin=0x%02x", gpin);
        c1_write(12'h034, 32'h0000_0005); // release SCL=1, SDA=1
        repeat (40) @(posedge ui_clk);
        c1_read(12'h038, gpin);
        assert (c1_scl === 1'b1 && c1_sda === 1'b1 && gpin[6:5] == 2'b11) else $fatal(1, "GPIO bit-bang high failed: gpin=0x%02x", gpin);

        // Clear lock counters and run 64-packet x 512 B PING <-> PONG burst
        c1_write(12'h004, 32'h0000_0045);
        c1_write(12'h004, 32'h0000_0005);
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

        // Verify ICAPE3 startup BOOTSTS readback + magic-unlocked IPROG hot-reload FSM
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

        // 1) Guard check: writing GO without "IPRG" unlock must NOT arm or fire IPROG
        c1_write(12'h040, 32'h0040_0000);
        c1_write(12'h044, 32'hBAD0_0000);
        c1_write(12'h048, 32'h474F_8008);
        repeat (200) @(posedge ui_clk);
        c1_read(12'h04C, v);
        assert (v[5] == 1'b0 && v[6] == 1'b0 && !c1_iprog_seen) else $fatal(1, "Guard failed: status=0x%08x iprog=%0b", v, c1_iprog_seen);

        // 2) Cancel check: arm a 512-cycle countdown, verify armed=1 & unlock consumed, then cancel with 0x0
        c1_write(12'h044, 32'h4950_5247); // "IPRG"
        c1_read(12'h04C, v);
        assert (v[4] == 1'b1) else $fatal(1, "Unlock bit did not set: 0x%08x", v);
        c1_write(12'h048, 32'h474F_8200); // "GO" + 512 freerun_clk cycles
        repeat (60) @(posedge ui_clk);
        c1_read(12'h04C, v);
        assert (v[4] == 1'b0 && v[5] == 1'b1 && !c1_iprog_seen) else $fatal(1, "Expected armed=1 unlocked=0: 0x%08x", v);
        c1_write(12'h048, 32'h0000_0000); // Cancel
        repeat (100) @(posedge ui_clk);
        c1_read(12'h04C, v);
        assert (v[5] == 1'b0 && !c1_iprog_seen) else $fatal(1, "Cancel failed: status=0x%08x iprog=%0b", v, c1_iprog_seen);

        // 3) Real IPROG fire check: unlock + WBSTAR=0x00400000 + 16-cycle countdown -> must assert SIM_CONFIGE3 iprog_b_0 low!
        // Note: once SIM_CONFIGE3 decodes CMD=IPROG (0x0F), it asserts iprog_b_0=0 and global glbl.GSR=1 (simulating FPGA wipe).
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
