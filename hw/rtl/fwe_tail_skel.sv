// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_tail_skel: option C tail-domain skeleton for the in-context go/no-go build (M2 study 4).
// Structure, not function: it exists so the 666.5 MHz tail domain is placed and routed inside the
// M4 floorplan and its timing/utilization are measured in context. The 32 fp32_fma_fast units run
// the real accumulator update (acc = fma(a, b, acc)) on LFSR-generated operands, so every unit is
// live and placed realistically; the multiplies, the two row_reduce16 instances and the two CDC
// FIFOs (operands in at 333.25 MHz, results out) are exercised by the same sequencer.
module fwe_tail_skel (
    input  logic        ui_clk,      // 333.25 MHz DDR4 UI clock
    input  logic        ui_rstn,     // peripheral_aresetn
    input  logic [31:0] k64_status,  // fwe_k64_array status, folded into status so the array survives synthesis
    output logic        tail_clk,    // 666.5 MHz tail domain clock (MMCM x2 + BUFGCE)
    output logic        tail_rstn,
    output logic [31:0] status
);

  // ---- tail clock: ui_clk x2 through an MMCM and one BUFGCE ----
  logic clkfb, clkfb_buf, clk0_unbuf, locked, mmcm_rst;
  logic ui_rst;
  assign ui_rst = ~ui_rstn;
  logic [3:0] mmcm_rst_ext;
  always_ff @(posedge ui_clk) begin
    if (ui_rst) begin
      mmcm_rst_ext <= 4'hF;
      mmcm_rst     <= 1'b1;
    end else begin
      mmcm_rst_ext <= {1'b0, mmcm_rst_ext[3:1]};
      mmcm_rst     <= |mmcm_rst_ext;
    end
  end

  MMCME4_ADV #(
    .BANDWIDTH("OPTIMIZED"),
    .CLKIN1_PERIOD(3.0003),          // 333.25 MHz
    .CLKFBOUT_MULT_F(4.0),           // VCO = 1333 MHz (DS922 -2: 800..1600)
    .DIVCLK_DIVIDE(1),
    .CLKOUT0_DIVIDE_F(2.0),          // 666.5 MHz
    .STARTUP_WAIT("FALSE")
  ) u_mmcm (
    .CLKIN1   (ui_clk),
    .CLKFBIN  (clkfb_buf),
    .CLKFBOUT (clkfb),
    .CLKOUT0  (clk0_unbuf),
    .RST      (mmcm_rst),
    .PWRDWN   (1'b0),
    .LOCKED   (locked),
    .CLKINSEL (1'b1)
  );
  BUFGCE u_bufg_ce (.I(clk0_unbuf), .CE(locked), .O(tail_clk));
  BUFG   u_bufg_fb (.I(clkfb), .O(clkfb_buf));

  // ---- tail reset: 2-FF sync plus a hold-off counter in the tail domain ----
  logic [1:0] rstn_sync;
  logic [7:0] rstn_cnt;
  always_ff @(posedge tail_clk) begin
    rstn_sync <= {rstn_sync[0], ui_rstn};
    if (!rstn_sync[1]) begin
      rstn_cnt <= 8'd0;
      tail_rstn <= 1'b0;
    end else if (rstn_cnt != 8'hFF) begin
      rstn_cnt  <= rstn_cnt + 1'b1;
      tail_rstn <= 1'b0;
    end else begin
      tail_rstn <= 1'b1;
    end
  end

  // ---- operand sequencer: two 64-bit LFSRs, one update per tail cycle ----
  logic [63:0] lfsr_a, lfsr_b;
  always_ff @(posedge tail_clk) begin
    if (!tail_rstn) begin
      lfsr_a <= 64'hACBD_18D9_3F71_2C45;
      lfsr_b <= 64'h2545_8C91_BE0F_7A16;
    end else begin
      lfsr_a <= {lfsr_a[62:0], lfsr_a[63] ^ lfsr_a[61] ^ lfsr_a[58] ^ lfsr_a[55]};
      lfsr_b <= {lfsr_b[62:0], lfsr_b[63] ^ lfsr_b[60] ^ lfsr_b[57] ^ lfsr_b[50]};
    end
  end

  // ---- 32 fp32_fma_fast: acc[i] = fma(op_a[i], op_b[i], acc[i]) ----
  // DONT_TOUCH: structure-only skeleton - the accumulators and every unit stay in the netlist so
  // synthesis and place-and-route measure the real option C tail, not a pruned remnant.
  (* DONT_TOUCH = "TRUE" *) logic [31:0][31:0] acc;
  (* DONT_TOUCH = "TRUE" *) logic [31:0][31:0] fma_y;
  logic fma_v [32];
  logic fma_sp [32];
  logic [3:0][31:0] mul_y;
  logic mul_v [4];
  logic mul_sp [4];

  genvar gi;
  generate
    for (gi = 0; gi < 32; gi++) begin : g_fma
      (* DONT_TOUCH = "TRUE" *) fp32_fma_fast #(.LAT(15)) u_fma (
        .clk(tail_clk), .rst(!tail_rstn), .in_valid(tail_rstn),
        .a(lfsr_a[31:0]), .b(lfsr_b[31:0]), .c(acc[gi]),
        .out_valid(fma_v[gi]), .y(fma_y[gi]), .special(fma_sp[gi])
      );
      always_ff @(posedge tail_clk) begin
        if (!tail_rstn) acc[gi] <= 32'd0;
        else            acc[gi] <= fma_y[gi];
      end
    end
  endgenerate

  // ---- 4 fp32_mul_fast ----
  generate
    for (gi = 0; gi < 4; gi++) begin : g_mul
      (* DONT_TOUCH = "TRUE" *) fp32_mul_fast #(.LAT(7)) u_mul (
        .clk(tail_clk), .rst(!tail_rstn), .in_valid(tail_rstn),
        .a(lfsr_a[31:0]), .b(lfsr_b[31:0]),
        .out_valid(mul_v[gi]), .y(mul_y[gi]), .special(mul_sp[gi])
      );
    end
  endgenerate

  // ---- 2 row_reduce16: lanes fed from the accumulator file ----
  logic rr_valid [2];
  logic [1:0][31:0] rr_res;
  logic rr_sp [2];
  logic rr_ovr [2];
  logic [4:0] rr_seq;
  always_ff @(posedge tail_clk) begin
    if (!tail_rstn) rr_seq <= 5'd0;
    else            rr_seq <= rr_seq + 1'b1;
  end
  // two instances, written out: Vivado's elaborator chokes on genvar indexing into packed
  // 2-D arrays inside BD module-reference cells (8-647 / 8-196 on the generate form)
  row_reduce16 u_rr0 (
    .clk(tail_clk), .rst(!tail_rstn),
    .col_valid(tail_rstn && !rr_seq[0]),
    .col_tag(rr_seq[4:0]),
    .lanes({acc[7], acc[6], acc[5], acc[4], acc[3], acc[2], acc[1], acc[0],
            acc[15], acc[14], acc[13], acc[12], acc[11], acc[10], acc[9], acc[8]}),
    .res_valid(rr_valid[0]), .res_tag(), .res(rr_res[0]),
    .special(rr_sp[0]), .col_ovr(rr_ovr[0])
  );
  row_reduce16 u_rr1 (
    .clk(tail_clk), .rst(!tail_rstn),
    .col_valid(tail_rstn && rr_seq[0]),
    .col_tag(rr_seq[4:0]),
    .lanes({acc[23], acc[22], acc[21], acc[20], acc[19], acc[18], acc[17], acc[16],
            acc[31], acc[30], acc[29], acc[28], acc[27], acc[26], acc[25], acc[24]}),
    .res_valid(rr_valid[1]), .res_tag(), .res(rr_res[1]),
    .special(rr_sp[1]), .col_ovr(rr_ovr[1])
  );

  // ---- CDC FIFOs: operands in at 333.25 MHz, results out ----
  logic [1023:0] ui_cnt;
  logic [1023:0] cdc_in_rdata;
  logic cdc_in_rvalid, cdc_in_wready;
  logic [1023:0] cdc_out_wdata;
  logic cdc_out_wready, cdc_out_rvalid;
  logic [1023:0] cdc_out_rdata;
  always_ff @(posedge ui_clk) begin
    if (!ui_rstn) ui_cnt <= '0;
    else          ui_cnt <= ui_cnt + 1'b1;
  end
  (* DONT_TOUCH = "TRUE" *) fwe_cdc_fifo #(.W(1024), .D(16)) u_cdc_in (
    .wclk(ui_clk), .wrst(!ui_rstn), .wvalid(1'b1), .wready(cdc_in_wready), .wdata(ui_cnt),
    .rclk(tail_clk), .rrst(!tail_rstn), .rready(1'b1), .rvalid(cdc_in_rvalid), .rdata(cdc_in_rdata)
  );
  (* DONT_TOUCH = "TRUE" *) fwe_cdc_fifo #(.W(1024), .D(16)) u_cdc_out (
    .wclk(tail_clk), .wrst(!tail_rstn), .wvalid(tail_rstn), .wready(cdc_out_wready),
    .wdata(cdc_out_wdata),
    .rclk(ui_clk), .rrst(!ui_rstn), .rready(1'b1), .rvalid(cdc_out_rvalid), .rdata(cdc_out_rdata)
  );
  logic [1023:0] cdc_out;
  always_comb begin
    cdc_out = 1024'd0;
    cdc_out[1023:960] = rr_res[1];
    cdc_out[959:896]  = rr_res[0];
    for (int k = 0; k < 4; k++) cdc_out[895 - 32*k -: 32] = mul_y[k];
    for (int k = 0; k < 24; k++) cdc_out[767 - 32*k -: 32] = fma_y[23 - k];
  end
  assign cdc_out_wdata = cdc_out;

  assign status = {k64_status[31:9], locked, tail_rstn, cdc_in_rvalid, cdc_out_rvalid,
                   acc[0][22:16] == 7'd0, 4'd0};
endmodule
