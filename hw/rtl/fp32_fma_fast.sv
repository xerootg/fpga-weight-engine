// SPDX-License-Identifier: GPL-3.0-only
//
// fp32_fma_fast: restricted fp32 FMA for the K=64 tail (M2 study 3). y = RN(a*b + c), round to nearest even,
// identical bits to fp32_fma whenever `special` is low. `special` is raised (and the output is meaningless)
// when any input is Inf/NaN, or the result would be subnormal or overflow — the host recomputes flagged rows
// on the CPU, the same contract as the engine's ERR_SPECIAL. Subnormal and zero INPUTS are handled exactly
// (subnormal inputs take exponent 1 with a zero implicit bit, as in fp32_fma; an exact zero product makes the
// result c, and exact cancellation gives +0).
//
// Fully pipelined, one operation per cycle, no backpressure. Latency LAT cycles from in_valid to out_valid.
// The datapath is split by hand into NST = 13 register stages sized for 333 MHz on UltraScale+ -2 (no retiming
// needed); LAT > NST adds plain output registers.
//
//   1      unpack, specials, exponents; multiplier operands registered (DSP A/B registers)
//   2..4   24x24 multiply (DSP M and P registers plus the cascade stage); exponent max and shift amounts;
//          the addend is aligned in parallel (coarse shift in 3, fine shift in 4)
//   5, 6   product alignment: coarse shift by multiples of 16, then fine shift 0..15, each with its sticky
//   7      add, or both subtractions and a select on the borrow
//   8, 9   leading-one search: per 8-bit group, then across groups
//   10     exponent, subnormal decision, normalization shift amount
//   11, 12 normalization shift (coarse, fine), guard and sticky, round decision
//   13     round increment, pack, overflow and special cases
//
// Method: the exact 48-bit product P and the 24-bit addend C are placed in a 77-bit field anchored at the
// larger of their top bit positions. The smaller operand is shifted right; bits shifted out of the field are
// ORed into field bit 0 (sticky). The field leaves at least 28 bits below the larger operand's leading one,
// enough that this approximation never changes the rounded result, including for subnormal operands.
module fp32_fma_fast #(
    parameter int LAT = 13
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        in_valid,
    input  logic [31:0] a,
    input  logic [31:0] b,
    input  logic [31:0] c,
    output logic        out_valid,
    output logic [31:0] y,
    output logic        special
);

  localparam int NST = 13;  // datapath register stages
  localparam int FW  = 77;  // alignment field width
  localparam int SW  = 78;  // sum width
  localparam int VW  = SW + 26;

  // Right shift with sticky, split in two register stages: coarse (multiples of 16) then fine (0..15).
  // Bits shifted below bit 0 are ORed into `lost`; the caller folds `lost` into its sticky bit.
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

  // Control fields that ride along to the last stage.
  typedef struct packed {
    logic        nan, inf, inf_s, pzero, czero, ps, cs;
    logic [31:0] c;
  } ctl_t;

  logic [NST:1] vld;  // valid per stage
  ctl_t         ctl [1:12];

  always_ff @(posedge clk) begin
    vld[1] <= rst ? 1'b0 : in_valid;
    for (int i = 2; i <= NST; i++) vld[i] <= rst ? 1'b0 : vld[i-1];
    for (int i = 2; i <= 12; i++) ctl[i] <= ctl[i-1];
  end

  // ---------------- stage 1: unpack, specials, exponents ----------------
  logic        a_s, b_s, c_s;
  logic [7:0]  a_e, b_e, c_e;
  logic [22:0] a_f, b_f, c_f;
  assign {a_s, a_e, a_f} = a;
  assign {b_s, b_e, b_f} = b;
  assign {c_s, c_e, c_f} = c;

  wire a_zero = (a_e == 8'd0) && (a_f == 23'd0);
  wire b_zero = (b_e == 8'd0) && (b_f == 23'd0);
  wire c_zero = (c_e == 8'd0) && (c_f == 23'd0);
  wire a_inf  = (a_e == 8'hff) && (a_f == 23'd0);
  wire b_inf  = (b_e == 8'hff) && (b_f == 23'd0);
  wire c_inf  = (c_e == 8'hff) && (c_f == 23'd0);
  wire a_nan  = (a_e == 8'hff) && (a_f != 23'd0);
  wire b_nan  = (b_e == 8'hff) && (b_f != 23'd0);
  wire c_nan  = (c_e == 8'hff) && (c_f != 23'd0);
  wire p_s    = a_s ^ b_s;

  wire signed [11:0] a_ee = (a_e == 8'd0) ? 12'sd1 : $signed({4'd0, a_e});
  wire signed [11:0] b_ee = (b_e == 8'd0) ? 12'sd1 : $signed({4'd0, b_e});
  wire signed [11:0] c_ee = (c_e == 8'd0) ? 12'sd1 : $signed({4'd0, c_e});

  // Value of P = a_m*b_m is P * 2^(a_ee + b_ee - 300); its top position (exponent of bit 48) is a_ee+b_ee-252.
  // Value of C is c_m * 2^(c_ee - 150); top position (bit 24) is c_ee - 126.
  logic [23:0]        q1_am, q1_bm, q1_cm;
  logic signed [11:0] q1_ptop, q1_ctop;

  always_ff @(posedge clk) begin
    ctl[1].nan   <= a_nan | b_nan | c_nan | (a_inf & b_zero) | (b_inf & a_zero) |
                    ((a_inf | b_inf) & c_inf & (p_s != c_s));
    ctl[1].inf   <= ~(a_nan | b_nan | c_nan) & (a_inf | b_inf | c_inf);  // masked by nan at the end
    ctl[1].inf_s <= (a_inf | b_inf) ? p_s : c_s;
    ctl[1].pzero <= a_zero | b_zero;
    ctl[1].czero <= c_zero;
    ctl[1].ps    <= p_s;
    ctl[1].cs    <= c_s;
    ctl[1].c     <= c;
    q1_am   <= {a_e != 8'd0, a_f};
    q1_bm   <= {b_e != 8'd0, b_f};
    q1_cm   <= {c_e != 8'd0, c_f};
    q1_ptop <= a_ee + b_ee - 12'sd252;
    q1_ctop <= c_zero ? -12'sd1024 : (c_ee - 12'sd126);
  end

  // ---------------- stages 2..4: multiply; exponent compare; addend alignment ----------------
  logic [47:0]        m2, m3, m4;
  logic [23:0]        q2_cm;
  logic signed [11:0] q2_e, q3_e, q4_e, q5_e, q6_e, q7_e, q8_e, q9_e;
  logic [6:0]         q2_shp, q2_shc, q3_shp, q4_shp, q5_shp;
  logic [3:0]         q3_shc_lo;
  logic [VW-1:0]      q3_cf;
  logic               q3_cl;
  logic [FW-1:0]      q4_cf, q5_cf, q6_cf;

  wire signed [11:0] s2_e   = (q1_ptop > q1_ctop) ? q1_ptop : q1_ctop;
  wire [11:0]        s2_shp = 12'(s2_e - q1_ptop);
  wire [11:0]        s2_shc = 12'(s2_e - q1_ctop);

  always_ff @(posedge clk) begin
    m2 <= q1_am * q1_bm;
    m3 <= m2;
    m4 <= m3;
    q2_cm  <= q1_cm;
    q2_e   <= s2_e;
    q2_shp <= (s2_shp > 12'd127) ? 7'd127 : s2_shp[6:0];
    q2_shc <= (s2_shc > 12'd127) ? 7'd127 : s2_shc[6:0];
    // stage 3: addend coarse shift (field in the top FW bits of a VW-bit word)
    q3_cf     <= shr16({q2_cm, {(VW - 24) {1'b0}}}, q2_shc[6:4]);
    q3_cl     <= lost16({q2_cm, {(VW - 24) {1'b0}}}, q2_shc[6:4]);
    q3_shc_lo <= q2_shc[3:0];
    q3_shp    <= q2_shp;
    q3_e      <= q2_e;
    // stage 4: addend fine shift; bits below the field go to its sticky bit
    begin
      logic [VW-1:0] f;
      f = q3_cf >> q3_shc_lo;
      q4_cf <= {f[VW-1 -: FW-1], f[VW-FW] | (|f[VW-FW-1:0]) | lost_lo(q3_cf, q3_shc_lo) | q3_cl};
    end
    q4_shp <= q3_shp;
    q4_e   <= q3_e;
  end

  // ---------------- stages 5, 6: product alignment ----------------
  logic [VW-1:0] q5_pf;
  logic          q5_pl;
  logic [3:0]    q5_shp_lo;
  logic [FW-1:0] q6_pf;

  always_ff @(posedge clk) begin
    q5_pf     <= shr16({m4, {(VW - 48) {1'b0}}}, q4_shp[6:4]);
    q5_pl     <= lost16({m4, {(VW - 48) {1'b0}}}, q4_shp[6:4]);
    q5_shp_lo <= q4_shp[3:0];
    q5_cf     <= q4_cf;
    q5_e      <= q4_e;
    begin
      logic [VW-1:0] f;
      f = q5_pf >> q5_shp_lo;
      q6_pf <= {f[VW-1 -: FW-1], f[VW-FW] | (|f[VW-FW-1:0]) | lost_lo(q5_pf, q5_shp_lo) | q5_pl};
    end
    q6_cf <= q5_cf;
    q6_e  <= q5_e;
  end

  // ---------------- stage 7: add / subtract ----------------
  wire [SW-1:0] s7_add = {1'b0, q6_pf} + {1'b0, q6_cf};
  wire [SW-1:0] s7_dpc = {1'b0, q6_pf} - {1'b0, q6_cf};
  wire [SW-1:0] s7_dcp = {1'b0, q6_cf} - {1'b0, q6_pf};
  wire          s7_same = (ctl[6].ps == ctl[6].cs);
  wire          s7_p_ge = ~s7_dpc[SW-1];  // borrow clear: pf >= cf

  logic [SW-1:0] q7_sum, q8_sum, q9_sum, q10_sum;
  logic          q7_sign, q8_sign, q9_sign, q10_sign, q11_sign, q12_sign;

  always_ff @(posedge clk) begin
    q7_sum  <= s7_same ? s7_add : (s7_p_ge ? s7_dpc : s7_dcp);
    q7_sign <= s7_same ? ctl[6].ps : (s7_p_ge ? ctl[6].ps : ctl[6].cs);
    q7_e    <= q6_e;
  end

  // ---------------- stages 8, 9: leading-one position ----------------
  localparam int NG = (SW + 7) / 8;
  logic [NG-1:0]      q8_gnz;
  logic [NG-1:0][2:0] q8_gidx;
  logic [6:0]         q9_msb;
  logic               q9_zero;

  always_ff @(posedge clk) begin
    for (int g = 0; g < NG; g++) begin
      logic [7:0] grp;
      grp = '0;
      for (int k = 0; k < 8; k++) if (8 * g + k < SW) grp[k] = q7_sum[8*g+k];
      q8_gnz[g]  <= |grp;
      q8_gidx[g] <= 3'd0;
      for (int k = 0; k < 8; k++) if (grp[k]) q8_gidx[g] <= 3'(k);
    end
    q8_sum  <= q7_sum;
    q8_sign <= q7_sign;
    q8_e    <= q7_e;

    begin
      logic [6:0] msb;
      msb = 7'd0;
      for (int g = 0; g < NG; g++) if (q8_gnz[g]) msb = {4'(g), q8_gidx[g]};
      q9_msb <= msb;
    end
    q9_zero <= ~|q8_gnz;
    q9_sum  <= q8_sum;
    q9_sign <= q8_sign;
    q9_e    <= q8_e;
  end

  // ---------------- stage 10: exponent and normalization shift ----------------
  // Sum bit k has weight 2^(E - 77 + k). Leading one at bit msb gives unbiased exponent E - 77 + msb.
  // The mantissa LSB sits at bit kl = max(msb - 23, -72 - E) (the second term is the 2^-149 subnormal grid).
  // Shifting {sum, 26 zeros} right by sh = kl + 24 leaves mant (25 bits), guard and the first sticky bit.
  logic [6:0]  q10_sh;
  logic        q10_normal;
  logic [8:0]  q10_bexp;  // biased exponent, valid when normal (1..383 fits; >= 255 overflows)

  always_ff @(posedge clk) begin
    logic signed [12:0] em;
    em         = 13'(q9_e) + 13'(q9_msb);    // E + msb
    q10_normal <= (em >= -13'sd49);            // normal result; otherwise subnormal -> special
    q10_sh     <= q9_msb + 7'd1;
    q10_bexp   <= 9'(em + 13'sd50);
    q10_sum    <= q9_sum;
    q10_sign   <= q9_sign;
  end

  // ---------------- stages 11, 12: normalization shift, round decision ----------------
  logic [VW-1:0] q11_x;
  logic          q11_l, q11_normal, q12_normal;
  logic [3:0]    q11_sh_lo;
  logic [7:0]    q11_ef0, q11_ef1, q12_ef0, q12_ef1;
  logic          q11_ovf0, q11_ovf1, q12_ovf0, q12_ovf1;
  logic          q11_zero, q12_zero;
  logic          q10_zero;
  logic [24:0]   q12_mant;
  logic          q12_rnd;

  always_ff @(posedge clk) begin
    q10_zero <= q9_zero;

    q11_x      <= shr16({q10_sum, 26'd0}, q10_sh[6:4]);
    q11_l      <= lost16({q10_sum, 26'd0}, q10_sh[6:4]);
    q11_sh_lo  <= q10_sh[3:0];
    q11_normal <= q10_normal;
    q11_ef0    <= q10_bexp[7:0];
    q11_ef1    <= q10_bexp[7:0] + 8'd1;
    q11_ovf0   <= (q10_bexp >= 9'd255);
    q11_ovf1   <= (q10_bexp >= 9'd254);
    q11_zero   <= q10_zero;
    q11_sign   <= q10_sign;

    begin
      logic [VW-1:0] w;
      logic          sticky;
      w      = q11_x >> q11_sh_lo;
      sticky = w[0] | lost_lo(q11_x, q11_sh_lo) | q11_l;
      q12_mant <= w[26:2];
      q12_rnd  <= w[1] & (sticky | w[2]);
    end
    q12_normal <= q11_normal;
    q12_ef0    <= q11_ef0;
    q12_ef1    <= q11_ef1;
    q12_ovf0   <= q11_ovf0;
    q12_ovf1   <= q11_ovf1;
    q12_zero   <= q11_zero;
    q12_sign   <= q11_sign;
  end

  // ---------------- stage 13: round, pack, special cases ----------------
  // Normal: mant has its leading one at bit 23; the rounded mantissa may carry to bit 24, which bumps the
  // exponent by one and leaves the fraction zero. Subnormal: mant < 2^23 and the rounded value is the encoding
  // itself (a carry to bit 23 becomes the smallest normal).
  logic [31:0] s13_y;
  logic        s13_special;

  always_comb begin
    logic [24:0] mr;
    logic [7:0]  ef;
    logic        ovf;
    ctl_t        k;
    k   = ctl[12];
    mr  = q12_mant + 25'(q12_rnd);
    ef  = mr[24] ? q12_ef1 : q12_ef0;
    ovf = q12_normal & (mr[24] ? q12_ovf1 : q12_ovf0);

    s13_special = 1'b0;
    if (k.nan | k.inf) begin
      s13_special = 1'b1;  // Inf/NaN input: output meaningless, host recomputes
    end else if (k.pzero) begin
      // Exact zero product: the result is c, except that +0 + -0 = +0 and -0 + -0 = -0.
      if (k.czero) s13_y = {k.ps & k.cs, 31'd0};
      else         s13_y = k.c;
    end else if (q12_zero) begin
      s13_y = 32'd0;  // exact cancellation: +0 in round-to-nearest
    end else if (ovf) begin
      s13_special = 1'b1;  // overflow: output meaningless, host recomputes
    end else if (q12_normal) begin
      s13_y = {q12_sign, ef, mr[22:0]};
    end else begin
      s13_special = 1'b1;  // subnormal result: output meaningless, host recomputes
    end
  end

  // ---------------- stage 13 register and optional output delay ----------------
  localparam int XD = LAT - NST;  // extra delay registers
  logic         vpipe [XD+1];
  logic [31:0]  ypipe [XD+1];
  logic         spipe [XD+1];

  always_comb vpipe[0] = vld[NST];
  always_ff @(posedge clk) begin
    ypipe[0] <= s13_y;
    spipe[0] <= s13_special;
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
    if (LAT < NST) $fatal(1, "fp32_fma: LAT (%0d) must be >= %0d", LAT, NST);
  end

endmodule
