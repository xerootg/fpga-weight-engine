// SPDX-License-Identifier: GPL-3.0-only
//
// fp32_fma_fast: restricted fp32 FMA for the K=64 tail (M2 study 3). y = RN(a*b + c), round to
// nearest even, identical bits to fp32_fma whenever `special` is low. `special` is raised (and the
// output is meaningless) when any input is Inf/NaN, or the result would be subnormal or overflow —
// the host recomputes flagged rows on the CPU, the same contract as the engine's ERR_SPECIAL.
// Subnormal and zero INPUTS are handled exactly (subnormal inputs take exponent 1 with a zero
// implicit bit, as in fp32_fma; an exact zero product makes the result c, and exact cancellation
// gives +0).
//
// Fully pipelined, one operation per cycle, no backpressure. Latency LAT cycles from in_valid to
// out_valid. The datapath is split by hand into NST = 15 register stages, re-pipelined from 13 for
// the 666 MHz tail domain (study 4): the exponent compare and the two shift-amount subtracts after
// stage 1 measured 2.07 ns together, so the compare, the difference, and the shift-amount muxes
// each get their own cycle. LAT > NST adds plain output registers.
//
//   1      unpack, specials, exponents; multiplier operands registered (DSP A/B registers)
//   2      24x24 multiply (DSP M register); exponent fields registered
//   3      multiply pipeline; exponent difference (one 12-bit subtract)
//   4      multiply pipeline; anchor exponent and shift amounts from the difference sign
//   5      multiply pipeline; addend coarse shift (multiples of 16) with its lost bits
//   6      multiply pipeline; addend fine shift, bits below the field fold into bit 0
//   7      multiply pipeline; product coarse alignment (multiples of 16) with its lost bits
//   8      multiply pipeline; product fine alignment
//   9      add, or both subtractions and a select on the borrow
//   10     leading-one search: per 8-bit group
//   11     leading-one search: across groups; exact-zero flag
//   12     exponent, subnormal decision, normalization shift amount, coarse shift and its lost bits
//   13     fine shift, guard and sticky, round decision
//   14     round increment, pack, overflow and special cases
//
// Method: the exact 48-bit product P and the 24-bit addend C are placed in a 77-bit field anchored
// at the larger of their top bit positions. The smaller operand is shifted right; bits shifted out
// of the field are ORed into field bit 0 (sticky). The field leaves at least 28 bits below the
// larger operand's leading one, enough that this approximation never changes the rounded result,
// including for subnormal operands.
module fp32_fma_fast #(
    parameter int LAT = 15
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

  localparam int NST = 15;  // datapath register stages
  localparam int FW  = 77;  // alignment field width
  localparam int SW  = 78;  // sum width
  localparam int VW  = SW + 26;

  // Right shift with sticky, split in two register stages: coarse (multiples of 16) then fine
  // (0..15). Bits shifted below bit 0 are ORed into `lost`; the caller folds `lost` into its
  // sticky bit.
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
  ctl_t         ctl [1:NST-1];

  always_ff @(posedge clk) begin
    for (int i = 2; i <= NST; i++) vld[i] <= rst ? 1'b0 : vld[i-1];
    for (int i = 2; i <= NST-1; i++) ctl[i] <= ctl[i-1];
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

  // Value of P = a_m*b_m is P * 2^(a_ee + b_ee - 300); its top position (exponent of bit 48) is
  // a_ee + b_ee - 252. Value of C is c_m * 2^(c_ee - 150); top position (bit 24) is c_ee - 126.
  logic [23:0]        q1_am, q1_bm, q1_cm;
  logic signed [11:0] q1_ptop, q1_ctop;

  always_ff @(posedge clk) begin
    vld[1] <= rst ? 1'b0 : in_valid;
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

  // ---------------- stage 2: multiply; exponent fields registered ----------------
  logic [47:0]        m2;
  logic [23:0]        q2_cm;
  logic signed [11:0] q2_ptop, q2_ctop;

  always_ff @(posedge clk) begin
    ctl[2]  <= ctl[1];
    m2      <= q1_am * q1_bm;
    q2_cm   <= q1_cm;
    q2_ptop <= q1_ptop;
    q2_ctop <= q1_ctop;
  end

  // ---------------- stage 3: multiply pipeline; exponent difference ----------------
  logic [47:0]        m3;
  logic [23:0]        q3_cm;
  logic signed [11:0] q3_dif;   // ptop - ctop; the shift amounts derive from its sign
  logic signed [11:0] q3_ctop;
  logic signed [11:0] q3_ptop;

  always_ff @(posedge clk) begin
    ctl[3]  <= ctl[2];
    m3      <= m2;
    q3_cm   <= q2_cm;
    q3_dif  <= q2_ptop - q2_ctop;
    q3_ctop <= q2_ctop;
    q3_ptop <= q2_ptop;
  end

  // ---------------- stage 4: anchor exponent and shift amounts ----------------
  logic [47:0] m4;
  logic [23:0] q4_cm;
  logic signed [11:0] q4_e;    // anchor = max(ptop, ctop)
  logic [6:0]  q4_shp;         // product shift = max(ctop - ptop, 0), clamped
  logic [6:0]  q4_shc;         // addend shift  = max(ptop - ctop, 0), clamped

  always_ff @(posedge clk) begin
    ctl[4]  <= ctl[3];
    m4      <= m3;
    q4_cm   <= q3_cm;
    q4_e    <= (q3_dif >= 0) ? q3_ptop : q3_ctop;
    q4_shc  <= (q3_dif >= 0) ? ((q3_dif > 12'sd127) ? 7'd127 : q3_dif[6:0]) : 7'd0;
    begin
      logic signed [12:0] ndif;
      ndif    = -q3_dif;  // 13 bits: -(-1024) = 1024 fits
      q4_shp  <= (q3_dif >= 0) ? 7'd0 : ((ndif > 13'sd127) ? 7'd127 : ndif[6:0]);
    end
  end

  // ---------------- stage 5: addend coarse shift ----------------
  logic [47:0] m5;
  logic [VW-1:0]      q5_cf;
  logic               q5_cl;
  logic [3:0]         q5_shc_lo;
  logic [6:0]         q5_shp;
  logic signed [11:0] q5_e;

  always_ff @(posedge clk) begin
    ctl[5]     <= ctl[4];
    m5         <= m4;
    // addend mantissa sits at the top of the word, above the alignment field
    q5_cf      <= shr16({q4_cm, {(VW - 24) {1'b0}}}, q4_shc[6:4]);
    q5_cl      <= lost16({q4_cm, {(VW - 24) {1'b0}}}, q4_shc[6:4]);
    q5_shc_lo  <= q4_shc[3:0];
    q5_shp     <= q4_shp;
    q5_e       <= q4_e;
  end

  // ---------------- stage 6: addend fine shift ----------------
  logic [47:0]        m6;
  logic [VW-1:0]      q6_cf;
  logic signed [11:0] q6_e;
  logic [6:0]         q6_shp;

  always_ff @(posedge clk) begin
    ctl[6] <= ctl[5];
    m6     <= m5;   // the product re-registers EVERY stage, or its path freezes on one op in streams
    begin
      logic [VW-1:0] f;
      f = q5_cf >> q5_shc_lo;
      q6_cf <= {f[VW-1 -: FW-1], f[VW-FW] | (|f[VW-FW-1:0]) | lost_lo(q5_cf, q5_shc_lo) | q5_cl};
    end
    q6_e   <= q5_e;
    q6_shp <= q5_shp;
  end

  // ---------------- stage 7: product coarse alignment ----------------
  logic [VW-1:0]      q7_pf;
  logic               q7_pl;
  logic [3:0]         q7_shp_lo;
  logic [VW-1:0]      q7_cf;
  logic signed [11:0] q7_e;

  always_ff @(posedge clk) begin
    ctl[7]     <= ctl[6];
    q7_pf      <= shr16({m6, {(VW - 48) {1'b0}}}, q6_shp[6:4]);
    q7_pl      <= lost16({m6, {(VW - 48) {1'b0}}}, q6_shp[6:4]);
    q7_shp_lo  <= q6_shp[3:0];
    q7_cf      <= q6_cf;
    q7_e       <= q6_e;
  end

  // ---------------- stage 8: product fine alignment ----------------
  logic [VW-1:0]      q8_pf;
  logic [VW-1:0]      q8_cf;
  logic signed [11:0] q8_e;

  always_ff @(posedge clk) begin
    ctl[8] <= ctl[7];
    begin
      logic [VW-1:0] f;
      f = q7_pf >> q7_shp_lo;
      q8_pf <= {f[VW-1 -: FW-1], f[VW-FW] | (|f[VW-FW-1:0]) | lost_lo(q7_pf, q7_shp_lo) | q7_pl};
    end
    q8_cf <= q7_cf;
    q8_e  <= q7_e;
  end

  // ---------------- stage 9: select the registered add/subtract result ----------------
  // The three candidate sums register at stage 8: the 78-bit carry chains then own one full cycle
  // each and stage 9 is a single mux (20 CARRY8 levels in one cycle measured 587 MHz).
  logic [SW-1:0]      q9_add, q9_dpc, q9_dcp;
  logic               q9_borrow;             // dpc sign: pf < cf
  logic               q9_same;
  logic signed [11:0] q9_e;

  wire [SW-1:0] s9_add = {1'b0, q8_pf} + {1'b0, q8_cf};
  wire [SW-1:0] s9_dpc = {1'b0, q8_pf} - {1'b0, q8_cf};
  wire [SW-1:0] s9_dcp = {1'b0, q8_cf} - {1'b0, q8_pf};

  always_ff @(posedge clk) begin
    ctl[9]     <= ctl[8];
    q9_add     <= s9_add;
    q9_dpc     <= s9_dpc;
    q9_dcp     <= s9_dcp;
    q9_borrow  <= s9_dpc[SW-1];
    q9_same    <= (ctl[8].ps == ctl[8].cs);
    q9_e       <= q8_e;
  end

  // ---------------- stage 10: result select on the borrow ----------------
  logic [SW-1:0]      q10_sum;
  logic               q10_sign;
  logic signed [11:0] q10_e;

  always_ff @(posedge clk) begin
    ctl[10] <= ctl[9];
    q10_sum  <= q9_same ? q9_add : (q9_borrow ? q9_dcp : q9_dpc);
    q10_sign <= q9_same ? ctl[9].ps : (q9_borrow ? ctl[9].cs : ctl[9].ps);
    q10_e    <= q9_e;
  end

  // ---------------- stage 11: leading-one groups ----------------
  localparam int NG = (SW + 7) / 8;
  logic [NG-1:0]      q11_gnz;
  logic [NG-1:0][2:0] q11_gidx;
  logic [SW-1:0]      q11_sum;
  logic               q11_sign;
  logic signed [11:0] q11_e;

  always_ff @(posedge clk) begin
    ctl[11] <= ctl[10];
    for (int g = 0; g < NG; g++) begin
      logic [7:0] grp;
      grp = '0;
      for (int k = 0; k < 8; k++) if (8 * g + k < SW) grp[k] = q10_sum[8*g+k];
      q11_gnz[g]  <= |grp;
      q11_gidx[g] <= 3'd0;
      for (int k = 0; k < 8; k++) if (grp[k]) q11_gidx[g] <= 3'(k);
    end
    q11_sum  <= q10_sum;
    q11_sign <= q10_sign;
    q11_e    <= q10_e;
  end

  // ---------------- stage 12: leading-one across groups; exact-zero flag ----------------
  logic [6:0]         q12_msb;
  logic               q12_zero;
  logic [SW-1:0]      q12_sum;
  logic               q12_sign;
  logic signed [11:0] q12_e;

  always_ff @(posedge clk) begin
    ctl[12] <= ctl[11];
    begin
      logic [6:0] msb;
      msb = 7'd0;
      for (int g = 0; g < NG; g++) if (q11_gnz[g]) msb = {4'(g), q11_gidx[g]};
      q12_msb <= msb;
    end
    q12_zero <= ~|q11_gnz;
    q12_sum  <= q11_sum;
    q12_sign <= q11_sign;
    q12_e    <= q11_e;
    if (in_valid) $display("s10: sum=%h sign=%b e=%0d | s11: msb=%0d zero=%b", q10_sum, q10_sign, q10_e, q12_msb, q12_zero);
  end

  // ---------------- stage 13: exponent, shift amount, coarse shift ----------------
  logic [VW-1:0] q13_x;
  logic          q13_l, q13_normal, q13_ovf0, q13_ovf1;
  logic [3:0]    q13_sh_lo;
  logic [8:0]    q13_ef;
  logic          q13_zero, q13_sign;

  always_ff @(posedge clk) begin
    logic signed [12:0] em;
    logic [6:0]         sh;
    ctl[13]    <= ctl[12];
    em         = 13'(q12_e) + 13'(q12_msb);    // E + msb
    q13_normal <= (em >= -13'sd49);            // normal result; otherwise subnormal -> special
    q13_ovf0   <= (em + 13'sd50 >= 13'sd255);
    q13_ovf1   <= (em + 13'sd50 >= 13'sd254);
    q13_ef     <= 8'(em + 13'sd50);
    sh         = q12_msb + 7'd1;               // leading one lands at VW bit 25
    q13_sh_lo  <= sh[3:0];
    q13_x      <= shr16({q12_sum, 26'd0}, 3'(sh[6:4]));
    q13_l      <= lost16({q12_sum, 26'd0}, 3'(sh[6:4]));
    q13_zero   <= q12_zero;
    q13_sign   <= q12_sign;
  end

  // ---------------- stage 14: fine shift, guard, sticky, round decision ----------------
  logic [24:0]  q14_mant;
  logic         q14_rnd;
  logic         q14_normal, q14_ovf0, q14_ovf1;
  logic [7:0]   q14_ef;
  logic         q14_zero, q14_sign;

  always_ff @(posedge clk) begin
    ctl[14] <= ctl[13];
    begin
      logic [VW-1:0] w;
      logic          sticky;
      w      = q13_x >> q13_sh_lo;
      sticky = w[0] | lost_lo(q13_x, q13_sh_lo) | q13_l;
      q14_mant <= w[26:2];
      q14_rnd  <= w[1] & (sticky | w[2]);
    end
    q14_normal <= q13_normal;
    q14_ovf0   <= q13_ovf0;
    q14_ovf1   <= q13_ovf1;
    q14_ef     <= q13_ef;
    q14_zero   <= q13_zero;
    q14_sign   <= q13_sign;
    if (in_valid) $display("s13: ef=%0d normal=%b mant=%h rnd=%b", q13_ef, q13_normal, q14_mant, q14_rnd);
  end

  // ---------------- stage 15: round, pack, special cases ----------------
  // Normal: mant has its leading one at bit 23; the rounded mantissa may carry to bit 24, which
  // bumps the exponent by one and leaves the fraction zero. Subnormal: mant < 2^23 and the rounded
  // value is the encoding itself (a carry to bit 23 becomes the smallest normal).
  logic [31:0] s15_y;
  logic        s15_special;

  always_comb begin
    logic [24:0] mr;
    logic [7:0]  ef;
    logic        ovf;
    ctl_t        k;
    k   = ctl[14];
    mr  = q14_mant + 25'(q14_rnd);
    ef  = mr[24] ? q14_ef + 8'd1 : q14_ef;
    ovf = q14_normal & (mr[24] ? q14_ovf1 : q14_ovf0);

    s15_special = 1'b0;
    if (k.nan | k.inf) begin
      s15_special = 1'b1;  // Inf/NaN input: output meaningless, host recomputes
    end else if (k.pzero) begin
      // Exact zero product: the result is c, except that +0 + -0 = +0 and -0 + -0 = -0.
      if (k.czero) s15_y = {k.ps & k.cs, 31'd0};
      else         s15_y = k.c;
    end else if (q14_zero) begin
      s15_y = 32'd0;  // exact cancellation: +0 in round-to-nearest
    end else if (ovf) begin
      s15_special = 1'b1;  // overflow: output meaningless, host recomputes
    end else if (q14_normal) begin
      s15_y = {q14_sign, ef, mr[22:0]};
    end else begin
      s15_special = 1'b1;  // subnormal result: output meaningless, host recomputes
    end
  end

  // ---------------- stage 14 register and optional output delay ----------------
  localparam int XD = LAT - NST;  // extra delay registers
  logic         vpipe [XD+1];
  logic [31:0]  ypipe [XD+1];
  logic         spipe [XD+1];

  always_comb vpipe[0] = vld[NST];
  always_ff @(posedge clk) begin
    ypipe[0]  <= s15_y;
    spipe[0]  <= s15_special;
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
