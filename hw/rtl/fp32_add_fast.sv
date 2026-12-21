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
// backpressure. NST = 8 register stages, the same layout discipline as the M1-verified fp32_fma
// (leading-one over two stages, coarse-then-fine normalization shift, guard at [1], LSB at [2],
// sticky at [0], mantissa taken from [26:2]).
//
//   1      unpack, specials; operand order by (exponent, mantissa) magnitude; exponent difference
//   2      align the small mantissa; lost bits fold into field bit 0 (sticky)
//   3      add (same signs) or subtract the magnitudes (big >= small by construction)
//   4, 5   leading-one search: per 8-bit group, then across groups
//   6      exponent, normal decision, coarse normalization shift and its lost bits
//   7      fine shift, guard and sticky, round decision
//   8      round increment, carry, pack, special cases
//
// Field convention (mirrors fp32_fma): the big operand's mantissa (implicit bit included) sits at
// field bits [75:52], so field bit k has weight 2^(e_eff - 202 + k) with e_eff the exponent-1-grid
// biased exponent. Alignment lost bits fold into bit 0; with the two round bits below the mantissa,
// an exponent gap beyond the field (d > 76) makes the small operand strictly less than a quarter
// LSB, so folding it into bit 0 as sticky can never create or destroy a tie. Ordering the operands
// by (exponent, mantissa) magnitude - not by exponent alone - makes the subtract exact: big >=
// small as field integers, so no negate stage exists (the draft's ~x-without-+1 corrupts the sticky
// of exact-tie subtractions, and a d = 0 subtract is the only case a smaller exponent can lose).
module fp32_add_fast #(
    parameter int LAT = 13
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
  localparam int NST = 8;
  localparam int FW  = 76;   // big mantissa at [75:52]
  localparam int SW  = 77;   // sum width (bit 76 = the add carry)
  localparam int VW  = SW + 26;

  // Right shift with sticky, split in two register stages: coarse (multiples of 16) then fine
  // (0..15). Bits shifted below bit 0 are ORed into `lost`; the next stage folds `lost` into its
  // sticky bit. Identical to fp32_fma's helpers.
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
    for (int i = 2; i <= NST-1; i++) spq[i] <= spq[i-1];
  end

  // ---------------- stage 1: unpack, specials, magnitude order, exponent difference ----------------
  logic        s1_as, s1_bs;
  logic [7:0]  s1_ae, s1_be;
  logic [22:0] s1_af, s1_bf;
  assign {s1_as, s1_ae, s1_af} = a;
  assign {s1_bs, s1_be, s1_bf} = b;

  wire s1_sp = (s1_ae == 8'hff) | (s1_be == 8'hff);

  // exponent-1 grid: a subnormal (e == 0) carries the same grid as e = 1 with implicit bit 0
  wire [7:0] s1_aee = (s1_ae == 8'd0) ? 8'd1 : s1_ae;
  wire [7:0] s1_bee = (s1_be == 8'd0) ? 8'd1 : s1_be;
  wire       s1_ord = (s1_bee > s1_aee) | ((s1_bee == s1_aee) &
                       ({s1_be != 8'd0, s1_bf} > {s1_ae != 8'd0, s1_af}));

  logic        q1_swap;    // b is the bigger magnitude
  logic [23:0] q1_big, q1_small;
  logic        q1_bigs, q1_same;  // big operand's sign; input signs equal
  logic [8:0]  q1_d;
  logic [7:0]  q1_ebig;

  always_ff @(posedge clk) begin
    spq[1]    <= s1_sp;
    q1_swap   <= s1_ord;
    q1_big    <= s1_ord ? {s1_be != 8'd0, s1_bf} : {s1_ae != 8'd0, s1_af};
    q1_small  <= s1_ord ? {s1_ae != 8'd0, s1_af} : {s1_be != 8'd0, s1_bf};
    q1_bigs   <= s1_ord ? s1_bs : s1_as;
    q1_same   <= ~(s1_as ^ s1_bs);
    q1_d      <= (s1_bee > s1_aee) ? (9'(s1_bee) - 9'(s1_aee)) : (9'(s1_aee) - 9'(s1_bee));
    q1_ebig   <= (s1_bee > s1_aee) ? s1_bee : s1_aee;
  end

  // ---------------- stage 2: align the small mantissa; lost bits fold into bit 0 ----------------
  logic [FW-1:0] q2_sf;
  logic [23:0]   q2_big;
  logic          q2_bigs, q2_same;
  logic [7:0]    q2_ebig;

  always_ff @(posedge clk) begin
    logic [FW-1:0] w;
    logic [7:0]    sh;
    logic          lost;
    sh   = (q1_d > 9'd76) ? 8'd76 : 8'(q1_d);
    w    = {q1_small, {(FW - 24) {1'b0}}} >> sh;
    lost = (q1_d > 9'd76) ? (|q1_small)
                          : (|( {q1_small, {(FW - 24) {1'b0}}} << (FW - sh) ));
    q2_sf    <= (w & ~76'd1) | 76'(lost);
    q2_big   <= q1_big;
    q2_bigs  <= q1_bigs;
    q2_same  <= q1_same;
    q2_ebig  <= q1_ebig;
  end

  // ---------------- stage 3: add, or subtract the magnitudes (big >= small always) ----------------
  wire [SW-1:0] s3_add = {1'b0, q2_big, 52'd0} + {1'b0, q2_sf};
  wire [SW-1:0] s3_dpc = {1'b0, q2_big, 52'd0} - {1'b0, q2_sf};

  logic [SW-1:0] q3_sum;
  logic          q3_sgn;    // result sign: the big operand's sign
  logic [7:0]    q3_ebig;

  always_ff @(posedge clk) begin
    q3_sum  <= q2_same ? s3_add : s3_dpc;
    q3_sgn  <= q2_bigs;
    q3_ebig <= q2_ebig;
  end

  // ---------------- stages 4, 5: leading-one position ----------------
  localparam int NG = (SW + 7) / 8;
  logic [NG-1:0]      q4_gnz;
  logic [NG-1:0][2:0] q4_gidx;
  logic               q4_sgn;
  logic [7:0]         q4_ebig;
  logic [SW-1:0]      q4_sum;
  logic [6:0]         q5_msb;
  logic               q5_zero;
  logic               q5_sgn;
  logic [7:0]         q5_ebig;
  logic [SW-1:0]      q5_sum;

  always_ff @(posedge clk) begin
    for (int g = 0; g < NG; g++) begin
      logic [7:0] grp;
      grp = '0;
      for (int k = 0; k < 8; k++) if (8 * g + k < SW) grp[k] = q3_sum[8*g+k];
      q4_gnz[g]  <= |grp;
      q4_gidx[g] <= 3'd0;
      for (int k = 0; k < 8; k++) if (grp[k]) q4_gidx[g] <= 3'(k);
    end
    q4_sgn  <= q3_sgn;
    q4_ebig <= q3_ebig;
    q4_sum  <= q3_sum;

    begin
      logic [6:0] msb;
      msb = 7'd0;
      for (int g = 0; g < NG; g++) if (q4_gnz[g]) msb = {4'(g), q4_gidx[g]};
      q5_msb <= msb;
    end
    q5_zero <= ~|q4_gnz;
    q5_sgn  <= q4_sgn;
    q5_ebig <= q4_ebig;
    q5_sum  <= q4_sum;
  end

  // ---------------- stage 6: exponent and coarse normalization shift ----------------
  // Sum bit k has weight 2^(e_eff - 202 + k); leading one at bit msb gives biased exponent
  // e_eff + msb - 202, so the biased exponent is e_eff + msb - 75 (range [-74, 255]).
  logic [VW-1:0] q6_x;
  logic          q6_l, q6_normal, q6_ovf0, q6_ovf1;
  logic [3:0]    q6_sh_lo;
  logic [8:0]    q6_ef0, q6_ef1;
  logic          q6_zero, q6_sgn;

  always_ff @(posedge clk) begin
    logic [VW-1:0]     v, f;
    logic signed [9:0] bexp;
    logic [6:0]        sh;
    bexp      = 10'(q5_ebig) + 10'(q5_msb) - 10'sd75;
    q6_normal <= (bexp >= 10'sd1) && (bexp <= 10'sd254);
    q6_ovf0   <= (bexp >= 10'sd255);
    q6_ovf1   <= (bexp >= 10'sd254);
    q6_ef0    <= 9'(bexp);
    q6_ef1    <= 9'(bexp + 10'sd1);
    sh        = q5_msb + 7'd1;                    // leading one lands at VW bit 25
    q6_sh_lo  <= sh[3:0];
    v         = {q5_sum, 26'd0};
    f         = shr16(v, 3'(sh[6:4]));
    q6_x      <= f;
    q6_l      <= lost16(v, 3'(sh[6:4]));
    q6_zero   <= q5_zero;
    q6_sgn    <= q5_sgn;
  end

  // ---------------- stage 7: fine shift, guard, sticky, round decision ----------------
  logic [24:0]  q7_mant;   // {carry slot [24], implicit at [23], fraction [22:0]}
  logic         q7_rnd;
  logic         q7_normal, q7_ovf0, q7_ovf1;
  logic [8:0]   q7_ef0, q7_ef1;
  logic         q7_zero, q7_sgn;

  always_ff @(posedge clk) begin
    logic [VW-1:0] w;
    logic          sticky;
    w      = q6_x >> q6_sh_lo;
    sticky = w[0] | lost_lo(q6_x, q6_sh_lo) | q6_l;
    q7_mant   <= w[26:2];
    q7_rnd    <= w[1] & (sticky | w[2]);
    q7_normal <= q6_normal;
    q7_ovf0   <= q6_ovf0;
    q7_ovf1   <= q6_ovf1;
    q7_ef0    <= q6_ef0;
    q7_ef1    <= q6_ef1;
    q7_zero   <= q6_zero;
    q7_sgn    <= q6_sgn;
  end

  // ---------------- stage 8: round, carry, pack, special cases ----------------
  logic [31:0] s8_y;
  logic        s8_special;

  always_comb begin
    logic [24:0] mr;
    logic [8:0]  ef;
    logic        ovf;
    mr  = q7_mant + 25'(q7_rnd);
    ef  = mr[24] ? q7_ef1 : q7_ef0;
    ovf = q7_normal & (mr[24] ? q7_ovf1 : q7_ovf0);
    s8_special = 1'b0;
    if (q7_zero) begin
      s8_y = 32'd0;  // exact cancellation: +0
    end else if (~q7_normal || ovf || spq[NST-1]) begin
      s8_special = 1'b1;  // subnormal, overflow, or Inf/NaN input: host recomputes
    end else begin
      s8_y = {q7_sgn, ef[7:0], mr[22:0]};
    end
  end

  // ---------------- output delay to LAT ----------------
  localparam int XD = LAT - NST;
  logic        vpipe [XD+1];
  logic [31:0] ypipe [XD+1];
  logic        spipe [XD+1];

  always_comb vpipe[0] = vld[NST];
  always_ff @(posedge clk) begin
    ypipe[0] <= s8_y;
    spipe[0] <= s8_special;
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
