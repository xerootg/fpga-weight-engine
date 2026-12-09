// SPDX-License-Identifier: GPL-3.0-only
//
// row_reduce: the AVX2 horizontal sum (hsum_float_8) of one row's eight lane accumulators,
//   result = ((a0 + a4) + (a2 + a6)) + ((a1 + a5) + (a3 + a7))
// Every add is fp32_fma(x, 1.0, y), which is exactly RN(x + y) (x * 1.0 is exact, signed zeros preserved).
// One fp32_fma per tree level: level 1 issues r_i = a_i + a_{i+4} for i = 0..3 on consecutive cycles, level 2
// issues s0 = r0 + r2 and s1 = r1 + r3 as r2 and r3 come out, level 3 issues s0 + s1. Rows arrive at most every
// 4 cycles, and each level is busy at most 4 cycles per row, so no stalls are needed.
module row_reduce #(
    parameter int LAT = 13
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        pair_valid,
    input  logic [1:0]  pair_idx,
    input  logic [31:0] pair_lo,
    input  logic [31:0] pair_hi,
    output logic        res_valid,
    output logic [31:0] res,
    output logic        special
);

  localparam logic [31:0] ONE = 32'h3f800000;

  // Collect the four lane pairs of a row, then hand the full set to the level-1 issue buffer.
  logic [5:0][31:0] col;
  logic [7:0][31:0] iss;
  logic [2:0]       icnt;  // 4 = idle

  always_ff @(posedge clk) begin
    if (rst) begin
      icnt <= 3'd4;
    end else begin
      if (icnt != 3'd4) icnt <= icnt + 3'd1;
      if (pair_valid) begin
        if (pair_idx != 2'd3) begin
          col[2*pair_idx]     <= pair_lo;
          col[2*pair_idx + 1] <= pair_hi;
        end else begin
          iss  <= {pair_hi, pair_lo, col};
          icnt <= 3'd0;
        end
      end
    end
  end

  // Level 1.
  wire         v1_in = (icnt != 3'd4);
  wire [1:0]   i1 = icnt[1:0];
  logic        v1, sp1;
  logic [31:0] y1;
  logic [1:0]  t1 [LAT];
  always_ff @(posedge clk) begin
    t1[0] <= i1;
    for (int i = 1; i < LAT; i++) t1[i] <= t1[i-1];
  end
  fp32_fma #(.LAT(LAT)) u_l1 (
    .clk(clk), .rst(rst), .in_valid(v1_in), .a(iss[i1]), .b(ONE), .c(iss[i1 + 3'd4]),
    .out_valid(v1), .y(y1), .special(sp1));

  // Level 2.
  logic [31:0] r0, r1;
  always_ff @(posedge clk) begin
    if (v1 && t1[LAT-1] == 2'd0) r0 <= y1;
    if (v1 && t1[LAT-1] == 2'd1) r1 <= y1;
  end
  wire         v2_in = v1 && t1[LAT-1][1];
  wire [31:0]  a2 = (t1[LAT-1] == 2'd2) ? r0 : r1;
  logic        v2, sp2;
  logic [31:0] y2;
  logic        t2 [LAT];
  always_ff @(posedge clk) begin
    t2[0] <= t1[LAT-1][0];
    for (int i = 1; i < LAT; i++) t2[i] <= t2[i-1];
  end
  fp32_fma #(.LAT(LAT)) u_l2 (
    .clk(clk), .rst(rst), .in_valid(v2_in), .a(a2), .b(ONE), .c(y1),
    .out_valid(v2), .y(y2), .special(sp2));

  // Level 3.
  logic [31:0] s0;
  always_ff @(posedge clk) if (v2 && !t2[LAT-1]) s0 <= y2;
  wire v3_in = v2 && t2[LAT-1];
  logic sp3;
  fp32_fma #(.LAT(LAT)) u_l3 (
    .clk(clk), .rst(rst), .in_valid(v3_in), .a(s0), .b(ONE), .c(y2),
    .out_valid(res_valid), .y(res), .special(sp3));

  assign special = sp1 | sp2 | sp3;

endmodule
