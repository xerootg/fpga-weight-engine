// SPDX-License-Identifier: GPL-3.0-only
//
// fp32_fma: IEEE 754 binary32 fused multiply-add, y = RN(a*b + c) with a single rounding.
// Round to nearest, ties to even. Subnormal inputs and outputs are kept (no flush to zero). Signed zeros follow
// IEEE: an exact zero sum of opposite-signed terms is +0. Any NaN input, Inf*0 or Inf-Inf gives the canonical
// quiet NaN 0x7fc00000; Inf inputs and overflow give Inf. `special` is raised with any NaN or Inf output.
//
// Fully pipelined, one operation per cycle, no backpressure. Latency LAT cycles from in_valid to out_valid
// (LAT >= 3). Three functional stages (multiply, align+add, normalize+round), then LAT-3 plain registers that
// synthesis retiming can spread into the stages.
//
// Method: the exact 48-bit product P and the 24-bit addend C are placed in a 77-bit field anchored at the
// larger of their top bit positions. The smaller operand is shifted right; bits shifted out of the field are
// ORed into field bit 0 (sticky). The field leaves at least 28 bits below the larger operand's leading one,
// enough that this approximation never changes the rounded result, including for subnormal operands.
module fp32_fma #(
    parameter int LAT = 10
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

  localparam int FW = 77;  // alignment field width

  // ---------------- stage 1: unpack, specials, 24x24 multiply ----------------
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

  wire s1_nan = a_nan | b_nan | c_nan | (a_inf & b_zero) | (b_inf & a_zero) |
                ((a_inf | b_inf) & c_inf & (p_s != c_s));
  wire s1_inf = ~s1_nan & (a_inf | b_inf | c_inf);
  wire s1_inf_s = (a_inf | b_inf) ? p_s : c_s;

  wire [23:0] a_m = {a_e != 8'd0, a_f};
  wire [23:0] b_m = {b_e != 8'd0, b_f};
  wire [23:0] c_m = {c_e != 8'd0, c_f};
  wire signed [11:0] a_ee = (a_e == 8'd0) ? 12'sd1 : $signed({4'd0, a_e});
  wire signed [11:0] b_ee = (b_e == 8'd0) ? 12'sd1 : $signed({4'd0, b_e});
  wire signed [11:0] c_ee = (c_e == 8'd0) ? 12'sd1 : $signed({4'd0, c_e});

  // Value of P = a_m*b_m is P * 2^(a_ee + b_ee - 300); its top position (exponent of bit 48) is a_ee+b_ee-252.
  // Value of C is c_m * 2^(c_ee - 150); top position (bit 24) is c_ee - 126.
  logic               r1_v, r1_nan, r1_inf, r1_inf_s, r1_pzero, r1_czero, r1_ps, r1_cs;
  logic [47:0]        r1_p;
  logic [23:0]        r1_cm;
  logic [31:0]        r1_c;
  logic signed [11:0] r1_ptop, r1_ctop;

  always_ff @(posedge clk) begin
    r1_v     <= rst ? 1'b0 : in_valid;
    r1_nan   <= s1_nan;
    r1_inf   <= s1_inf;
    r1_inf_s <= s1_inf_s;
    r1_pzero <= a_zero | b_zero;
    r1_czero <= c_zero;
    r1_ps    <= p_s;
    r1_cs    <= c_s;
    r1_p     <= a_m * b_m;
    r1_cm    <= c_m;
    r1_c     <= c;
    r1_ptop  <= a_ee + b_ee - 12'sd252;
    r1_ctop  <= c_zero ? -12'sd1024 : (c_ee - 12'sd126);
  end

  // ---------------- stage 2: align and add ----------------
  function automatic logic [FW-1:0] align(input logic [FW-1:0] v, input logic [11:0] sh);
    logic [2*FW-1:0] w;
    logic [7:0]      s;
    s = (sh > 12'd127) ? 8'd127 : sh[7:0];
    w = {v, {FW{1'b0}}} >> s;
    align = {w[2*FW-1:FW+1], w[FW] | (|w[FW-1:0])};
  endfunction

  wire signed [11:0] s2_e  = (r1_ptop > r1_ctop) ? r1_ptop : r1_ctop;
  wire [11:0]        s2_shp = 12'(s2_e - r1_ptop);
  wire [11:0]        s2_shc = 12'(s2_e - r1_ctop);
  wire [FW-1:0]      s2_pf = align({r1_p, {(FW - 48) {1'b0}}}, s2_shp);
  wire [FW-1:0]      s2_cf = align({r1_cm, {(FW - 24) {1'b0}}}, s2_shc);
  wire               s2_p_ge = (s2_pf >= s2_cf);
  wire [FW:0]        s2_sum = (r1_ps == r1_cs) ? ({1'b0, s2_pf} + {1'b0, s2_cf}) :
                               s2_p_ge ? ({1'b0, s2_pf} - {1'b0, s2_cf}) : ({1'b0, s2_cf} - {1'b0, s2_pf});
  wire               s2_sign = (r1_ps == r1_cs) ? r1_ps : (s2_p_ge ? r1_ps : r1_cs);

  logic               r2_v, r2_nan, r2_inf, r2_inf_s, r2_pzero, r2_czero, r2_ps, r2_cs, r2_sign;
  logic [31:0]        r2_c;
  logic [FW:0]        r2_sum;
  logic signed [11:0] r2_e;

  always_ff @(posedge clk) begin
    r2_v     <= rst ? 1'b0 : r1_v;
    r2_nan   <= r1_nan;
    r2_inf   <= r1_inf;
    r2_inf_s <= r1_inf_s;
    r2_pzero <= r1_pzero;
    r2_czero <= r1_czero;
    r2_ps    <= r1_ps;
    r2_cs    <= r1_cs;
    r2_c     <= r1_c;
    r2_sum   <= s2_sum;
    r2_sign  <= s2_sign;
    r2_e     <= s2_e;
  end

  // ---------------- stage 3: normalize and round ----------------
  // Sum bit k has weight 2^(E - 77 + k). Leading one at bit msb gives unbiased exponent E - 77 + msb.
  // The mantissa LSB sits at bit kl = max(msb - 23, -72 - E) (the second term is the 2^-149 subnormal grid).
  localparam int VW = FW + 1 + 26;
  logic [31:0] s3_y;
  logic        s3_special;

  always_comb begin
    int          msb;
    int          kl_n, kl_s, kl, sh;
    logic        normal;
    logic [VW-1:0] v, w, lowmask;
    logic [24:0] mant;
    logic        guard, sticky, rnd;
    logic [25:0] mant_r;
    logic [35:0] val;
    int          bexp;

    msb = 0;
    for (int i = 0; i <= FW; i++) if (r2_sum[i]) msb = i;
    kl_n   = msb - 23;
    kl_s   = -72 - int'(r2_e);
    normal = (kl_n >= kl_s);
    kl     = normal ? kl_n : kl_s;
    // kl >= -23, so shifting {sum, 26 zeros} right by kl + 26 - 2 leaves mant, guard and one sticky bit.
    sh = kl + 24;
    if (sh > VW) sh = VW;
    v       = {r2_sum, 26'd0};
    w       = v >> sh;
    lowmask = ~({VW{1'b1}} << sh);
    mant    = w[26:2];
    guard   = w[1];
    sticky  = w[0] | (|(v & lowmask));
    rnd     = guard & (sticky | mant[0]);
    mant_r  = {1'b0, mant} + 26'(rnd);
    bexp    = int'(r2_e) + msb + 50;
    if (normal) val = (36'(bexp - 1) << 23) + 36'(mant_r);
    else        val = 36'(mant_r);

    s3_special = 1'b0;
    if (r2_nan) begin
      s3_y = 32'h7fc00000;
      s3_special = 1'b1;
    end else if (r2_inf) begin
      s3_y = {r2_inf_s, 31'h7f800000};
      s3_special = 1'b1;
    end else if (r2_pzero) begin
      // Exact zero product: the result is c, except that +0 + -0 = +0 and -0 + -0 = -0.
      if (r2_czero) s3_y = {r2_ps & r2_cs, 31'd0};
      else          s3_y = r2_c;
    end else if (r2_sum == '0) begin
      s3_y = 32'd0;  // exact cancellation: +0 in round-to-nearest
    end else if (val >= 36'h07f800000) begin
      s3_y = {r2_sign, 31'h7f800000};  // overflow rounds to Inf under RN
      s3_special = 1'b1;
    end else begin
      s3_y = {r2_sign, val[30:0]};
    end
  end

  // ---------------- output delay ----------------
  logic [LAT-3:0] vpipe;
  logic [31:0]    ypipe [LAT-2];
  logic           spipe [LAT-2];

  always_ff @(posedge clk) begin
    vpipe[0] <= rst ? 1'b0 : r2_v;
    ypipe[0] <= s3_y;
    spipe[0] <= s3_special;
    for (int i = 1; i < LAT - 2; i++) begin
      vpipe[i] <= rst ? 1'b0 : vpipe[i-1];
      ypipe[i] <= ypipe[i-1];
      spipe[i] <= spipe[i-1];
    end
  end

  assign out_valid = vpipe[LAT-3];
  assign y         = ypipe[LAT-3];
  assign special   = spipe[LAT-3] & vpipe[LAT-3];

  initial begin
    if (LAT < 3) $fatal(1, "fp32_fma: LAT must be >= 3");
  end

endmodule
