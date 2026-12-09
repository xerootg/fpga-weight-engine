// SPDX-License-Identifier: GPL-3.0-only
// Unit bench: fp32_fma against correctly rounded fmaf vectors (host/refgen/fmagen.c).
// Plusargs: +VEC=<file>  (lines: a b c y, hex)
`timescale 1ns / 1ps
module tb_fp32_fma #(
    parameter int LAT = 13
);
  logic clk = 0, rst = 1;
  always #1 clk = ~clk;

  logic        in_valid = 0;
  logic [31:0] a, b, c;
  logic        out_valid, special;
  logic [31:0] y;

  fp32_fma #(.LAT(LAT)) dut (.*);

  logic [31:0] exp_q[$];
  logic [31:0] in_q[$][3];
  int n_in = 0, n_out = 0, n_bad = 0, n_nan = 0;

  function automatic bit is_nan(input logic [31:0] v);
    return (v[30:23] == 8'hff) && (v[22:0] != 0);
  endfunction

  always @(posedge clk) begin
    if (out_valid) begin
      logic [31:0] e;
      e = exp_q.pop_front();
      n_out++;
      if (is_nan(e)) begin
        n_nan++;
        if (!is_nan(y) || !special) begin
          n_bad++;
          if (n_bad <= 20) $display("BAD #%0d: expected NaN got %08x special=%0d", n_out, y, special);
        end
      end else if (y !== e) begin
        n_bad++;
        if (n_bad <= 20) $display("BAD #%0d: a=%08x b=%08x c=%08x expected %08x got %08x", n_out,
                                  in_q[n_out-1][0], in_q[n_out-1][1], in_q[n_out-1][2], e, y);
      end
    end
  end

  initial begin
    string vec;
    int fd, r;
    logic [31:0] va, vb, vc, vy;
    if (!$value$plusargs("VEC=%s", vec)) vec = "fma.hex";
    fd = $fopen(vec, "r");
    if (fd == 0) $fatal(1, "cannot open %s", vec);
    repeat (4) @(posedge clk);
    rst <= 0;
    while (!$feof(fd)) begin
      r = $fscanf(fd, "%h %h %h %h\n", va, vb, vc, vy);
      if (r != 4) break;
      @(negedge clk);
      in_valid = 1; a = va; b = vb; c = vc;
      exp_q.push_back(vy);
      in_q.push_back('{va, vb, vc});
      n_in++;
    end
    @(negedge clk);
    in_valid = 0;
    repeat (LAT + 4) @(posedge clk);
    $display("fp32_fma: vectors=%0d checked=%0d nan_cases=%0d mismatches=%0d", n_in, n_out, n_nan, n_bad);
    if (n_bad == 0 && n_out == n_in && n_in > 0) $display("FMA PASS");
    else $display("FMA FAIL");
    $finish;
  end
endmodule
