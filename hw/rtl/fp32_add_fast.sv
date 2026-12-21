// SPDX-License-Identifier: GPL-3.0-only
//
// fp32_add_fast: restricted fp32 adder for the K=64 tail's horizontal sum (M2 study 3; 7 adds per
// (row, col) in the hsum_float_8 tree). y = RN(a + b), round to nearest even, identical bits to a
// general fp32 add whenever `special` is low. `special` is raised (output meaningless; the host
// recomputes the row, the engine's ERR_SPECIAL contract) when any input is Inf/NaN or the result
// would be subnormal or overflow. Subnormal and zero INPUTS are handled exactly: a subnormal takes
// the exponent-1 grid with a zero implicit bit, an exact cancellation gives +0.
//
// DSP-free: no multiplier, unlike fp32_fma in add mode. Fully pipelined, one op per cycle, no
// backpressure. NST = 10 register stages, re-pipelined from 8 for the 666 MHz tail domain
// (study 4): the input unpack/order path and the align barrel each measured over 1.5 ns at the
// old depth, so the inputs are registered first and the align split into coarse and fine shifts.
//
//   1      input registers
//   2      unpack, specials; operand order by (exponent, mantissa) magnitude; exponent difference
//   3      align coarse shift (16-byte granularity) and its lost bits
//   4      align fine shift; lost bits and the boundary bit fold into field bit 0 (sticky)
//   5      add (same signs) or subtract the magnitudes (big >= small by construction)
//   6, 7   leading-one search: per 8-bit group, then across groups
//   8      exponent, normal decision, coarse normalization shift and its lost bits
//   9      fine shift, guard and sticky, round decision
//   10     round increment, carry, pack, special cases
//
// Field convention (mirrors fp32_fma): the big operand's mantissa (implicit bit included) sits at
// field bits [75:52], so field bit k has weight 2^(e_eff - 202 + k) with e_eff the exponent-1-grid
// biased exponent. The small operand's bits that fall below field bit 0 are ORed into bit 0
// together with bit 0 itself (the boundary bit), so the sticky is exact; with the two round bits
// below the mantissa, an exponent gap beyond the field (d > 76) makes the small operand strictly
// less than a quarter LSB, so this fold can never create or destroy a tie. Ordering the operands
// by (exponent, mantissa) magnitude - not by exponent alone - makes the subtract exact: big >=
// small as field integers, so no negate stage exists (a ~x-without-+1 negate corrupts the sticky
// of exact-tie subtractions, and a d = 0 subtract is the only case a smaller exponent can lose).
module fp32_add_fast #(
    parameter int LAT = 10
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        in_valid,
    input  logic [31:0] a,
    input  logic [31:0] b,
    output logic        out_valid,
    output logic [31:0] y,
    output logic        special
);
  localparam int NST = 8 + 2;
  localparam int FW  = 76;   // big mantissa at [75:52]
  localparam int SW  = 77;   // sum width (bit 76 = the add carry)
  localparam int VW  = SW + 26;

  function automatic logic [VW-1:0] shr16(input logic [VW-1:0] v, input logic [2:0] hi);
    shr16 = v >> {hi, 4'd0};
  endfunction
  function automatic logic lost16(input logic [VW-1:0] v, input logic [2:0] hi);
    logic [7:0] gnz;
    gnz = '0;
    for (int g = 0; g < 7; g++)
      for (int k = 0; k < 16; k++) if (16 * g + k < VW) gnz[g] = gnz[g] | v[16*g+k];
    lost16 = 1'b0;
    for (int g = 0; g < 7; g++) if (3'(g) < hi) lost16 = lost16 | gnz[g];
  endfunction
  function automatic logic lost_lo(input logic [VW-1:0] v, input logic [3:0] lo);
    lost_lo = 1'b0;
    for (int i = 0; i < 15; i++) if (4'(i) < lo) lost_lo = lost_lo | v[i];
  endfunction

  logic [NST:1] vld;
  logic         spq [NST];

  always_ff @(posedge clk) begin
    vld[1] <= rst ? 1'b0 : in_valid;
    for (int i = 2; i <= NST; i++) vld[i] <= rst ? 1'b0 : vld[i-1];
    for (int i = 3; i <= NST-1; i++) spq[i] <= spq[i-1];
  end

  // ---------------- stage 1: input registers ----------------
  logic        s1_as, s1_bs;
  logic [7:0]  s1_ae, s1_be;
  logic [22:0] s1_af, s1_bf;
  logic        q0_as, q0_bs;
  logic [7:0]  q0_ae, q0_be;
  logic [22:0] q0_af, q0_bf;

  always_ff @(posedge clk) begin
    {q0_as, q0_ae, q0_af} <= a;
    {q0_bs, q0_be, q0_bf} <= b;
  end

  // ---------------- stage 2: unpack, specials, magnitude order, exponent difference ----------------
  wire s1_sp = (q0_ae == 8'hff) || (q0_be == 8'hff);

  // exponent-1 grid: a subnormal (e == 0) carries the same grid as e = 1 with implicit bit 0
  wire [7:0] s2_aee = (q0_ae == 8'd0) ? 8'd1 : q0_ae;
  wire [7:0] s2_bee = (q0_be == 8'd0) ? 8'd1 : q0_be;
  wire       s2_ord = (s2_bee > s2_aee) | ((s2_bee == s2_aee) &
                       ({q0_be != 8'd0, q0_bf} > {q0_ae != 8'd0, q0_af}));

  logic        q1_swap;    // b is the bigger magnitude
  logic [23:0] q1_big, q1_small;
  logic        q1_bigs, q1_same;  // big operand's sign; input signs equal
  logic [8:0]  q1_d;
  logic [7:0]  q1_ebig;

  always_ff @(posedge clk) begin
    spq[2]    <= s1_sp;
    q1_swap   <= s2_ord;
    q1_big    <= s2_ord ? {q0_be != 8'd0, q0_bf} : {q0_ae != 8'd0, q0_af};
    q1_small  <= s2_ord ? {q0_ae != 8'd0, q0_af} : {q0_be != 8'd0, q0_bf};
    q1_bigs   <= s2_ord ? q0_bs : q0_as;
    q1_same   <= ~(q0_as ^ q0_bs);
    q1_d      <= (s2_bee > s2_aee) ? (9'(s2_bee) - 9'(s2_aee)) : (9'(s2_aee) - 9'(s2_bee));
    q1_ebig   <= (s2_bee > s2_aee) ? s2_bee : s2_aee;
  end

  // ---------------- stage 3: align coarse shift ----------------
  logic [FW-1:0] q2_wc;     // value >> (16 * sh coarse)
  logic          q2_lostc;  // OR of the bits shifted below the coarse point
  logic [3:0]    q2_shf;    // remaining fine shift
  logic [23:0]   q2_big;
  logic          q2_bigs, q2_same;
  logic [7:0]    q2_ebig;

  always_ff @(posedge clk) begin
    logic [FW-1:0] w;
    logic [7:0]    sh;
    sh = (q1_d > 9'd76) ? 8'd76 : 8'(q1_d);
    w  = {q1_small, {(FW - 24) {1'b0}}} >> {sh[7:4], 4'd0};
    q2_wc    <= w;
    case (sh[7:4])
      4'd0:    q2_lostc <= 1'b0;
      4'd1:    q2_lostc <= |({q1_small, {(FW - 24) {1'b0}}} & 76'h0000_0000_0000_FFFF);
      4'd2:    q2_lostc <= |({q1_small, {(FW - 24) {1'b0}}} & 76'h0000_0000_FFFF_FFFF);
      4'd3:    q2_lostc <= |({q1_small, {(FW - 24) {1'b0}}} & 76'h0000_FFFF_FFFF_FFFF);
      default: q2_lostc <= |({q1_small, {(FW - 24) {1'b0}}} & 76'h00FF_FFFF_FFFF_FFFF);
    endcase
    q2_shf   <= sh[3:0];
    q2_big   <= q1_big;
    q2_bigs  <= q1_bigs;
    q2_same  <= q1_same;
    q2_ebig  <= q1_ebig;
  end

  // ---------------- stage 4: align fine shift; sticky fold into field bit 0 ----------------
  logic [FW-1:0] q3_sf;
  logic [23:0]   q3_big;
  logic          q3_bigs, q3_same;
  logic [7:0]    q3_ebig;

  always_ff @(posedge clk) begin
    logic [FW-1:0] f;
    logic          lostf;
    f      = q2_wc >> q2_shf;
    lostf  = |(q2_wc & ((76'd1 << q2_shf) - 76'd1));
    // field bit 0 keeps its own boundary bit and folds everything below it
    q3_sf    <= (f & ~76'd1) | 76'(f[0] | q2_lostc | lostf);
    q3_big   <= q2_big;
    q3_bigs  <= q2_bigs;
    q3_same  <= q2_same;
    q3_ebig  <= q2_ebig;
  end

  // ---------------- stage 5: add, or subtract the magnitudes (big >= small always) ----------------
  wire [SW-1:0] s5_add = {1'b0, q3_big, 52'd0} + {1'b0, q3_sf};
  wire [SW-1:0] s5_dpc = {1'b0, q3_big, 52'd0} - {1'b0, q3_sf};

  logic [SW-1:0] q4_sum;
  logic          q4_sgn;    // result sign: the big operand's sign
  logic [7:0]    q4_ebig;

  always_ff @(posedge clk) begin
    q4_sum  <= q3_same ? s5_add : s5_dpc;
    q4_sgn  <= q3_bigs;
    q4_ebig <= q3_ebig;
  end

  // ---------------- stages 6, 7: leading-one position ----------------
  localparam int NG = (SW + 7) / 8;
  logic [NG-1:0]      q5_gnz;
  logic [NG-1:0][2:0] q5_gidx;
  logic               q5_sgn;
  logic [7:0]         q5_ebig;
  logic [SW-1:0]      q5_sum;
  logic [6:0]         q6_msb;
  logic               q6_zero;
  logic               q6_sgn;
  logic [7:0]         q6_ebig;
  logic [SW-1:0]      q6_sum;

  always_ff @(posedge clk) begin
    for (int g = 0; g < NG; g++) begin
      logic [7:0] grp;
      grp = '0;
      for (int k = 0; k < 8; k++) if (8 * g + k < SW) grp[k] = q4_sum[8*g+k];
      q5_gnz[g]  <= |grp;
      q5_gidx[g] <= 3'd0;
      for (int k = 0; k < 8; k++) if (grp[k]) q5_gidx[g] <= 3'(k);
    end
    q5_sgn  <= q4_sgn;
    q5_ebig <= q4_ebig;
    q5_sum  <= q4_sum;

    begin
      logic [6:0] msb;
      msb = 7'd0;
      for (int g = 0; g < NG; g++) if (q5_gnz[g]) msb = {4'(g), q5_gidx[g]};
      q6_msb <= msb;
    end
    q6_zero <= ~|q5_gnz;
    q6_sgn  <= q5_sgn;
    q6_ebig <= q5_ebig;
    q6_sum  <= q5_sum;
  end

  // ---------------- stage 8: exponent and coarse normalization shift ----------------
  // Sum bit k has weight 2^(e_eff - 202 + k); leading one at bit msb gives biased exponent
  // e_eff + msb - 202, so the biased exponent is e_eff + msb - 75 (range [-74, 255]).
  logic [VW-1:0] q7_x;
  logic          q7_l, q7_normal, q7_ovf0, q7_ovf1;
  logic [3:0]    q7_sh_lo;
  logic [8:0]    q7_ef0, q7_ef1;
  logic          q7_zero, q7_sgn;

  always_ff @(posedge clk) begin
    logic [VW-1:0]     v, f;
    logic signed [9:0] bexp;
    logic [6:0]        sh;
    bexp      = 10'(q6_ebig) + 10'(q6_msb) - 10'sd75;
    q7_normal <= (bexp >= 10'sd1) && (bexp <= 10'sd254);
    q7_ovf0   <= (bexp >= 10'sd255);
    q7_ovf1   <= (bexp >= 10'sd254);
    q7_ef0    <= 9'(bexp);
    q7_ef1    <= 9'(bexp + 10'sd1);
    sh        = q6_msb + 7'd1;                    // leading one lands at VW bit 25
    q7_sh_lo  <= sh[3:0];
    v         = {q6_sum, 26'd0};
    f         = shr16(v, 3'(sh[6:4]));
    q7_x      <= f;
    q7_l      <= lost16(v, 3'(sh[6:4]));
    q7_zero   <= q6_zero;
    q7_sgn    <= q6_sgn;
  end

  // ---------------- stage 9: fine shift, guard, sticky, round decision ----------------
  logic [24:0]  q8_mant;   // {carry slot [24], implicit at [23], fraction [22:0]}
  logic         q8_rnd;
  logic         q8_normal, q8_ovf0, q8_ovf1;
  logic [8:0]   q8_ef0, q8_ef1;
  logic         q8_zero, q8_sgn;

  always_ff @(posedge clk) begin
    logic [VW-1:0] w;
    logic          sticky;
    w      = q7_x >> q7_sh_lo;
    sticky = w[0] | lost_lo(q7_x, q7_sh_lo) | q7_l;
    q8_mant   <= w[26:2];
    q8_rnd    <= w[1] & (sticky | w[2]);
    q8_normal <= q7_normal;
    q8_ovf0   <= q7_ovf0;
    q8_ovf1   <= q7_ovf1;
    q8_ef0    <= q7_ef0;
    q8_ef1    <= q7_ef1;
    q8_zero   <= q7_zero;
    q8_sgn    <= q7_sgn;
  end

  // ---------------- stage 10: round, carry, pack, special cases ----------------
  logic [31:0] s10_y;
  logic        s10_special;

  always_comb begin
    logic [24:0] mr;
    logic [8:0]  ef;
    logic        ovf;
    mr  = q8_mant + 25'(q8_rnd);
    ef  = mr[24] ? q8_ef1 : q8_ef0;
    ovf = q8_normal & (mr[24] ? q8_ovf1 : q8_ovf0);
    s10_special = 1'b0;
    if (q8_zero) begin
      s10_y = 32'd0;  // exact cancellation: +0
    end else if (~q8_normal || ovf || spq[NST-1]) begin
      s10_special = 1'b1;  // subnormal, overflow, or Inf/NaN input: host recomputes
    end else begin
      s10_y = {q8_sgn, ef[7:0], mr[22:0]};
    end
  end

  // ---------------- output delay to LAT ----------------
  localparam int XD = LAT - NST;
  logic        vpipe [XD+1];
  logic [31:0] ypipe [XD+1];
  logic        spipe [XD+1];

  always_comb vpipe[0] = vld[NST];
  always_ff @(posedge clk) begin
    ypipe[0] <= s10_y;
    spipe[0] <= s10_special;
    for (int i = 1; i <= XD; i++) begin
      vpipe[i] <= rst ? 1'b0 : vpipe[i-1];
      ypipe[i] <= ypipe[i-1];
      spipe[i] <= spipe[i-1];
    end
  end

  assign out_valid = vpipe[XD];
  assign y         = ypipe[XD];
  assign special   = spipe[XD] & vpipe[XD];

  initial begin
    if (LAT < NST) $fatal(1, "fp32_add_fast: LAT (%0d) must be >= %0d", LAT, NST);
  end

endmodule
