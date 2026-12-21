// SPDX-License-Identifier: GPL-3.0-only
//
// fp32_mul_fast: restricted fp32 multiplier for the K=64 tail's 20 per-(row,col) d-block products
// (M2 study 3; the op is `d4d8 = w_blk.d() * a_blk.d`). y = RN(a*b), round to nearest even,
// identical bits to a general fp32 multiply whenever `special` is low. `special` is raised (output
// meaningless; the host recomputes the row, the engine's ERR_SPECIAL contract) when any input is
// Inf/NaN, zero, or subnormal; when b's mantissa needs more than the 11 bits an exact fp16->fp32
// conversion provides (IQ4_XS block d is fp16, so f[12:0] is always zero in real data; the flag
// keeps the multiply a 24x11 -- ONE DSP48E2 -- instead of a 24x24); or when the result would be
// subnormal or overflow.
//
// Fully pipelined, one op per cycle, no backpressure. NST = 6 register stages; LAT >= NST, extra
// latency is plain output registers.
//
//   1  unpack, flags; mantissas registered (DSP A/B)
//   2  24x11 multiply (exact 35-bit product, single DSP)
//   3  leading-one groups
//   4  msb, biased exponent, shift amount
//   5  normalize shift (implicit to bit 24), guard, exact sticky
//   6  round increment, carry, pack
//
// Method: a = am * 2^(ae-150) with am = {1, a_f}; b = bm * 2^(be-137) with bm = {1, b_f[22:13]}
// (equal to {1, b_f} for an fp16-exact b, since b_f[12:0] is zero). P = am*bm is exact; its leading
// one sits at bit 33 or 34, so the result biased exponent is (ae+be-160) + msb - 33 and one shift by
// 9 or 10 places puts implicit/fraction/guard in a 25-bit window with an exact sticky.
module fp32_mul_fast #(
    parameter int LAT = 6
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

  localparam int NST = 6;

  logic [NST:1] vld;
  always_ff @(posedge clk) begin
    vld[1] <= rst ? 1'b0 : in_valid;
    for (int i = 2; i <= NST; i++) vld[i] <= rst ? 1'b0 : vld[i-1];
  end

  // ---------------- stage 1: unpack, flags, DSP operand registers ----------------
  logic        s1_as, s1_bs;
  logic [7:0]  s1_ae, s1_be;
  logic [22:0] s1_af, s1_bf;
  assign {s1_as, s1_ae, s1_af} = a;
  assign {s1_bs, s1_be, s1_bf} = b;

  wire s1_sp = (s1_ae == 8'd0) || (s1_ae == 8'hff) || (s1_be == 8'd0) || (s1_be == 8'hff) ||
               (s1_bf[12:0] != 13'd0);   // b must be fp16-exact: f = {h[9:0], 13'b0} (11-bit mantissa)

  logic [23:0]        q1_am;
  logic [10:0]        q1_bm;
  logic               q1_sp, q1_sgn;
  logic signed [9:0]  q1_esum;  // ae + be - 127, range [-125, 381]

  always_ff @(posedge clk) begin
    q1_am   <= {1'b1, s1_af};
    q1_bm   <= {1'b1, s1_bf[22:13]};
    q1_sp   <= s1_sp;
    q1_sgn  <= s1_as ^ s1_bs;
    q1_esum <= 10'(s1_ae) + 10'(s1_be) - 10'sd127;
  end

  // ---------------- stage 2: multiply ----------------
  logic [34:0]       q2_p;
  logic              q2_sp, q2_sgn;
  logic signed [9:0] q2_esum;

  always_ff @(posedge clk) begin
    q2_p    <= q1_am * q1_bm;
    q2_sp   <= q1_sp;
    q2_sgn  <= q1_sgn;
    q2_esum <= q1_esum;
  end

  // ---------------- stage 3: leading-one groups (and the stage's copy of the product) ----------------
  localparam int NG = 5;  // 40 >= 35
  logic [NG-1:0]      q3_gnz;
  logic [NG-1:0][2:0] q3_gidx;
  logic               q3_sp, q3_sgn;
  logic signed [9:0]  q3_esum;
  logic [34:0]        q3_p;

  always_ff @(posedge clk) begin
    for (int g = 0; g < NG; g++) begin
      logic [7:0] grp;
      grp = '0;
      for (int k = 0; k < 8; k++) if (8 * g + k < 35) grp[k] = q2_p[8*g+k];
      q3_gnz[g]  <= |grp;
      q3_gidx[g] <= 3'd0;
      for (int k = 0; k < 8; k++) if (grp[k]) q3_gidx[g] <= 3'(k);
    end
    q3_sp   <= q2_sp;
    q3_sgn  <= q2_sgn;
    q3_esum <= q2_esum;
    q3_p    <= q2_p;   // the product must re-register EVERY stage, or its path runs one op ahead
                       // of the exponent path in back-to-back streams (the FMA re-registers m2-m4)
  end

  // ---------------- stage 4: msb, exponent, shift amount ----------------
  logic [5:0]         q4_msb;   // 33 or 34 for unflagged ops
  logic [3:0]         q4_sh;    // msb - 24
  logic signed [9:0]  q4_bexp;  // esum + msb[0]; result biased exponent before carry
  logic               q4_normal;
  logic               q4_sp, q4_sgn;
  logic [34:0]        q4_p;

  always_ff @(posedge clk) begin
    logic [5:0] msb;
    msb = 6'd0;
    for (int g = 0; g < NG; g++) if (q3_gnz[g]) msb = {3'(g), q3_gidx[g]};
    q4_msb    <= msb;
    q4_sh     <= 4'(msb - 6'd24);
    q4_bexp   <= q3_esum + 10'(msb) - 10'sd33;
    q4_normal <= (q3_esum + 10'(msb) - 10'sd33 >= 10'sd1) &&
                 (q3_esum + 10'(msb) - 10'sd33 <= 10'sd254);
    q4_sp     <= q3_sp;
    q4_sgn    <= q3_sgn;
    q4_p      <= q3_p;
  end

  // ---------------- stage 5: normalize shift, guard, exact sticky ----------------
  logic [24:0]  q5_w;      // {implicit, fraction[22:1], guard}
  logic         q5_sticky;
  logic         q5_rnd;    // guard & (sticky | fraction lsb)
  logic         q5_normal, q5_sp, q5_sgn;
  logic signed [9:0] q5_bexp;

  always_ff @(posedge clk) begin
    logic [34:0] w;
    w        = q4_p >> q4_sh;
    q5_w     <= w[24:0];
    q5_sticky <= |(q4_p & ((36'd1 << q4_sh) - 36'd1));
    q5_rnd   <= w[0] & (|(q4_p & ((36'd1 << q4_sh) - 36'd1)) | w[1]);
    q5_normal <= q4_normal;
    q5_sp    <= q4_sp;
    q5_sgn   <= q4_sgn;
    q5_bexp  <= q4_bexp;
  end

  // ---------------- stage 6: round, carry, pack ----------------
  logic [31:0] s6_y;
  logic        s6_special;

  always_comb begin
    logic [24:0] mr;
    logic [8:0]  ef;
    mr = {1'b0, q5_w[24:1]} + 25'(q5_rnd);
    ef = 9'(q5_bexp[7:0]) + 9'(mr[24]);
    s6_special = q5_sp || !q5_normal || (q5_normal && (q5_bexp >= 10'sd254) && mr[24]) ||
                 (q5_normal && (q5_bexp >= 10'sd255));
    s6_y = s6_special ? 32'd0 : {q5_sgn, ef[7:0], mr[22:0]};
  end

  // ---------------- output delay to LAT ----------------
  localparam int XD = LAT - NST;
  logic        vpipe [XD+1];
  logic [31:0] ypipe [XD+1];
  logic        spipe [XD+1];

  always_comb vpipe[0] = vld[NST];
  always_ff @(posedge clk) begin
    ypipe[0]  <= s6_y;
    spipe[0]  <= s6_special;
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
    if (LAT < NST) $fatal(1, "fp32_mul_fast: LAT (%0d) must be >= %0d", LAT, NST);
  end

endmodule
