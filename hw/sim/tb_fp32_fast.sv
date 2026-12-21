// SPDX-License-Identifier: GPL-3.0-only
//
// Bit-exactness bench for the restricted fp32 tail units (M2 study 3).
// fp32_fma_fast is checked against glibc fmaf through DPI-C; fp32_add_fast and fp32_mul_fast against IEEE
// single addition/multiplication in the bench itself (each rounds once, so shortreal arithmetic is the
// reference). The check rule for all three: whenever the true result is a normal (or exact zero), the unit
// must return those exact bits with special low; whenever the true result is subnormal, overflow, NaN/Inf,
// or the unit's own restriction fires (fp32_mul_fast: subnormal/zero/Inf/NaN input, b not fp16-exact), the
// unit must raise special. Vector classes: uniform random normals, near-cancellation, exponent gaps up to
// 90, real-kernel shapes (fp16-scale x fp32-scale times an exact int25 with an accumulator addend), and
// edge values.
`timescale 1ns/1ps
module tb_fp32_fast;
  logic clk = 1'b0;
  always #1.5 clk = ~clk;

  logic rst;
  logic        fma_v = 1'b0, add_v = 1'b0, mul_v = 1'b0;
  logic [31:0] fma_a, fma_b, fma_c, add_a, add_b, mul_a, mul_b;
  logic        fma_outv, fma_sp, add_outv, add_sp, mul_outv, mul_sp;
  logic [31:0] fma_y, add_y, mul_y;

  fp32_fma_fast #(.LAT(14)) u_fma (
    .clk(clk), .rst(rst), .in_valid(fma_v), .a(fma_a), .b(fma_b), .c(fma_c),
    .out_valid(fma_outv), .y(fma_y), .special(fma_sp));
  fp32_add_fast #(.LAT(10)) u_add (
    .clk(clk), .rst(rst), .in_valid(add_v), .a(add_a), .b(add_b),
    .out_valid(add_outv), .y(add_y), .special(add_sp));
  fp32_mul_fast #(.LAT(7)) u_mul (
    .clk(clk), .rst(rst), .in_valid(mul_v), .a(mul_a), .b(mul_b),
    .out_valid(mul_outv), .y(mul_y), .special(mul_sp));

  import "DPI-C" context function int unsigned fmaf_bits(int unsigned a, int unsigned b, int unsigned c);
  import "DPI-C" context function int unsigned fadd_bits(int unsigned a, int unsigned b);
  import "DPI-C" context function int unsigned fmul_bits(int unsigned a, int unsigned b);

  int n_sent_f = 0, n_sent_a = 0, n_sent_m = 0, n_chk_f = 0, n_chk_a = 0, n_chk_m = 0, errors = 0;
  int n_outv_f = 0, n_outv_a = 0, n_outv_m = 0;
  int f_flag = 0, a_flag = 0, m_flag = 0;
  logic [31:0] fqa_a [$], fqa_b [$], fqa_c [$], fqa_s [$];
  logic [31:0] aqa_a [$], aqa_b [$], aqa_s [$];
  logic [31:0] mqa_a [$], mqa_b [$], mqa_s [$];

  always @(negedge clk) begin
    if (fma_outv) n_outv_f++;
    if (add_outv) n_outv_a++;
    if (mul_outv) n_outv_m++;
  end

  // vector streams, one op per cycle into each unit
  int SEED = 12345;
  function automatic int unsigned rnd();
    SEED = SEED * 1103515245 + 12345;
    return 32'(SEED);
  endfunction

  function automatic logic [31:0] rand_normal(input int emin, input int emax);
    logic [31:0] v;
    v = 32'(rnd());
    return {v[31], 8'(emin + (rnd() % (emax - emin + 1))), v[22:0]};
  endfunction

  task automatic push_fma(input logic [31:0] va, input logic [31:0] vb, input logic [31:0] vc);
    fqa_a.push_back(va); fqa_b.push_back(vb); fqa_c.push_back(vc);
    fma_a <= va; fma_b <= vb; fma_c <= vc; fma_v <= 1'b1;
    n_sent_f++;
  endtask

  task automatic push_add(input logic [31:0] va, input logic [31:0] vb);
    aqa_a.push_back(va); aqa_b.push_back(vb);
    add_a <= va; add_b <= vb; add_v <= 1'b1;
    n_sent_a++;
    if (n_sent_a <= 6) $display("[push add #%0d t=%0t] a=%h b=%h", n_sent_a, $time, va, vb);
  endtask

  task automatic push_mul(input logic [31:0] va, input logic [31:0] vb);
    mqa_a.push_back(va); mqa_b.push_back(vb); mqa_s.push_back(n_sent_m);
    mul_a <= va; mul_b <= vb; mul_v <= 1'b1;
    n_sent_m++;
    if (n_sent_m <= 8) $display("[push mul #%0d t=%0t] a=%h b=%h", n_sent_m, $time, va, vb);
  endtask

  // reference bits of a single-precision multiply (rounds once, like the add)
  function automatic logic [31:0] mul_ref(input logic [31:0] ab, input logic [31:0] bb);
    mul_ref = fmul_bits(ab, bb);
  endfunction

  // real-kernel shape: a = fp16-scale-derived d (exact fp16 -> fp32), b = exact int25 as float, c = acc
  function automatic logic [31:0] rand_d_like();
    logic [15:0] h;
    logic [31:0] w;
    h = 16'(rnd() & 16'h7bff);          // any finite fp16 pattern incl. subnormal fp16
    w = {h[15], h[14:10], h[9:0], 13'd0};
    return w;
  endfunction
  function automatic logic [31:0] rand_int25();
    logic [31:0] v;
    int mag;
    v = 32'(rnd());
    mag = (rnd() % 2) ? (rnd() % 25) + 1 : 25;  // often full-width
    return {v[31], 8'(127 + mag - 1), v[22:0] & (32'h007f_ffff >> (24 - mag))};
  endfunction

  initial begin
    rst = 1'b1;
    repeat (5) @(posedge clk);
    rst <= 1'b0;
  end

  // drivers start on the first posedge with rst low, so no op is driven into the reset window
  // (a reset-window op is eaten by the DUT's valid gate and desyncs the queue pairing)

  // driver
  initial begin
    logic [31:0] va, vb, vc;
    @(posedge clk);
    while (rst) @(posedge clk);
    while (n_sent_f < 300000) begin
      @(posedge clk);
      case (n_sent_f % 5)
        0, 1: begin  // uniform random normals
          va = rand_normal(1, 254); vb = rand_normal(1, 254); vc = rand_normal(1, 254);
        end
        2: begin     // real-kernel shape
          va = rand_d_like(); vb = rand_int25(); vc = rand_normal(118, 135);
        end
        3: begin     // near-cancellation and gaps on the FMA too
          va = rand_normal(1, 254);
          vb = 32'h3f800000;  // 1.0
          vc = {va[31], va[30:23], va[22:0] ^ (32'(rnd()) & 32'h0000_ffff)};
        end
        default: begin  // edges
          case (n_sent_f % 20)
            0:  va = 32'h00000000;                       // +0
            1:  va = 32'h80000000;                       // -0
            2:  va = 32'h7f7fffff;                       // max normal
            3:  va = 32'h00800000;                       // min normal
            4:  va = 32'h00000001;                       // subnormal -> flag path
            5:  va = 32'h7f800000;                       // Inf -> flag
            6:  va = 32'h7fc00000;                       // NaN -> flag
            7:  va = 32'h3f800000;                       // 1.0
            default: va = rand_normal(1, 254);
          endcase
          vb = rand_normal(1, 254); vc = rand_normal(1, 254);
        end
      endcase
      push_fma(va, vb, vc);
    end
    @(posedge clk);
    fma_v <= 1'b0;
  end

  initial begin
    logic [31:0] va, vb;
    int gap;
    @(posedge clk);
    while (rst) @(posedge clk);
    while (n_sent_a < 300000) begin
      @(posedge clk);
      case (n_sent_a % 4)
        0, 1: begin  // random normals with controlled exponent gaps
          va = rand_normal(1, 254);
          gap = (rnd() % 90);
          vb = {va[31] ^ 32'(rnd()[0]), 8'(va[30:23] - 8'(gap)), va[22:0] ^ 32'(rnd())};
        end
        2: begin     // near-cancellation: same exponent, close mantissas
          va = rand_normal(100, 140);
          vb = {~va[31], va[30:23], va[22:0] ^ (32'(rnd()) & 32'h0000_00ff)};
        end
        default: begin  // edges
          case (n_sent_a % 20)
            0:  va = 32'h00000000;
            1:  va = 32'h80000000;
            2:  va = 32'h7f7fffff;
            3:  va = 32'h00800000;
            4:  va = 32'h00000001;
            5:  va = 32'h7f800000;
            6:  va = 32'h7fc00000;
            default: va = rand_normal(1, 254);
          endcase
          vb = rand_normal(1, 254);
        end
      endcase
      push_add(va, vb);
    end
    @(posedge clk);
    add_v <= 1'b0;
  end

  initial begin
    logic [31:0] va, vb;
    int pick;
    @(posedge clk);
    while (rst) @(posedge clk);
    while (n_sent_m < 300000) begin
      @(posedge clk);
      case (n_sent_m % 5)
        0, 1: begin  // real shape: full fp32 normal x fp16-exact (IQ4_XS d x Q8_K d)
          va = rand_normal(1, 254); vb = rand_d_like();
        end
        2: begin     // b with full 24-bit mantissa: the 11-bit restriction must flag
          va = rand_normal(1, 254); vb = rand_normal(1, 254);
        end
        3: begin     // extreme exponent products
          pick = rnd() % 3;
          case (pick)
            0: begin va = rand_normal(1, 1);       vb = rand_d_like(); end  // subnormal result -> flag
            1: begin va = rand_normal(254, 254);   vb = rand_normal(1, 254); end  // near overflow
            default: begin va = rand_normal(254, 254); vb = rand_normal(1, 1); end  // normal span
          endcase
        end
        default: begin  // edges
          case (n_sent_m % 20)
            0:  va = 32'h00000000;
            1:  va = 32'h80000000;
            2:  va = 32'h7f7fffff;
            3:  va = 32'h00800000;
            4:  va = 32'h00000001;
            5:  va = 32'h7f800000;
            6:  va = 32'h7fc00000;
            7:  va = 32'h3f800000;
            default: va = rand_normal(1, 254);
          endcase
          vb = rand_d_like();
        end
      endcase
      push_mul(va, vb);
    end
    @(posedge clk);   // let the last op's in_valid be sampled before dropping it
    mul_v <= 1'b0;
  end

  // checkers (negedge sampling: read the DUT's committed NBA outputs, never race them)
  always @(negedge clk) begin
    logic [31:0] exp_bits, ea, eb, ec;
    logic exp_flag;
    if (!rst && fma_outv) begin
      ea = fqa_a.pop_front(); eb = fqa_b.pop_front(); ec = fqa_c.pop_front();
      exp_bits = fmaf_bits(ea, eb, ec);
      exp_flag = ((exp_bits[30:23] == 8'd0) && (exp_bits[22:0] != 0)) || (exp_bits[30:23] == 8'hff);
      if (exp_flag) begin
        f_flag++;
        if (!fma_sp) begin
          errors++;
          $display("FMA missing flag: a=%h b=%h c=%h exp=%h got=%h sp=%b", ea, eb, ec, exp_bits, fma_y, fma_sp);
        end
      end else if (fma_sp !== 1'b0 || fma_y !== exp_bits) begin
        errors++;
        $display("FMA mismatch: a=%h b=%h c=%h exp=%h got=%h sp=%b", ea, eb, ec, exp_bits, fma_y, fma_sp);
      end
      n_chk_f++;
    end
  end

  always @(negedge clk) begin
    logic [31:0] exp_bits, ea, eb;
    logic exp_flag;
    if (!rst && add_outv) begin
      ea = aqa_a.pop_front(); eb = aqa_b.pop_front();
      exp_bits = fadd_bits(ea, eb);
      if (n_chk_a < 4) $display("[out  add chk=%0d t=%0t] a=%h b=%h exp=%h got=%h sp=%b",
                                n_chk_a, $time, ea, eb, exp_bits, add_y, add_sp);
      exp_flag = ((exp_bits[30:23] == 8'd0) && (exp_bits[22:0] != 0)) || (exp_bits[30:23] == 8'hff);
      if (exp_flag) begin
        a_flag++;
        if (!add_sp) begin
          errors++;
          $display("ADD missing flag: a=%h b=%h exp=%h got=%h sp=%b", ea, eb, exp_bits, add_y, add_sp);
        end
      end else if (add_sp !== 1'b0 || add_y !== exp_bits) begin
        errors++;
        if (n_chk_a - a_flag < 8)
          $display("ADD mismatch: a=%h b=%h exp=%h got=%h sp=%b expflag=%b t=%0t",
                   ea, eb, exp_bits, add_y, add_sp, exp_flag, $time);
      end
      n_chk_a++;
    end
  end

  always @(negedge clk) begin
    logic [31:0] exp_bits, ea, eb, seq;
    logic exp_flag, in_flag;
    if (!rst && mul_outv) begin
      ea = mqa_a.pop_front(); eb = mqa_b.pop_front(); seq = mqa_s.pop_front();
      exp_bits = mul_ref(ea, eb);
      in_flag  = (ea[30:23] == 8'd0) || (ea[30:23] == 8'hff) ||
                 (eb[30:23] == 8'd0) || (eb[30:23] == 8'hff) || (eb[12:0] != 13'd0);
      // a normal x normal product can only land in the e == 0 range by underflow, and the unit
      // flags the whole subnormal range (any e == 0 result, zero included)
      exp_flag = in_flag || (exp_bits[30:23] == 8'd0) || (exp_bits[30:23] == 8'hff);
      if (n_chk_m < 4 || ((mul_sp !== 1'b0 || mul_y !== exp_bits) && exp_flag == 1'b0 && n_chk_m > 299000))
        $display("[out mul chk=%0d seq=%0d t=%0t] a=%h b=%h exp=%h got=%h sp=%b infl=%b",
                 n_chk_m, seq, $time, ea, eb, exp_bits, mul_y, mul_sp, in_flag);
      if (exp_flag) begin
        m_flag++;
        if (!mul_sp) begin
          errors++;
          $display("MUL missing flag: a=%h b=%h exp=%h got=%h sp=%b", ea, eb, exp_bits, mul_y, mul_sp);
        end
      end else if (mul_sp !== 1'b0 || mul_y !== exp_bits) begin
        errors++;
        $display("MUL mismatch: a=%h b=%h exp=%h got=%h sp=%b", ea, eb, exp_bits, mul_y, mul_sp);
      end
      n_chk_m++;
    end
  end

  initial begin
    #6000000;
    $display("OUTV: fma %0d add %0d mul %0d", n_outv_f, n_outv_a, n_outv_m);
    if (errors == 0 && n_chk_f == n_sent_f && n_chk_a == n_sent_a && n_chk_m == n_sent_m)
      $display("FAST PASS: %0d fma (%0d flagged), %0d add (%0d flagged), %0d mul (%0d flagged), 0 mismatches",
               n_chk_f, f_flag, n_chk_a, a_flag, n_chk_m, m_flag);
    else
      $display("FAST FAIL: errors=%0d fma %0d/%0d add %0d/%0d mul %0d/%0d",
               errors, n_chk_f, n_sent_f, n_chk_a, n_sent_a, n_chk_m, n_sent_m);
    $finish;
  end

endmodule
