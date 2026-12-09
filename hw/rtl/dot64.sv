// SPDX-License-Identifier: GPL-3.0-only
//
// dot64: 64 int8 x int8 products reduced to 16 quad sums, quad[q] = sum over k = 0..3 of w[4q+k] * a[4q+k].
// Quads 0..7 are the eight AVX2 lanes of sub-block 2*cidx, quads 8..15 those of sub-block 2*cidx+1.
// |quad| <= 4 * 127 * 127 = 64,516, so 18 signed bits. Two register stages, no backpressure.
// (In fabric each quad maps to a 4-deep DSP48E2 cascade; written behaviourally here.)
module dot64 #(
    parameter int TW = 1
) (
    input  logic                   clk,
    input  logic                   rst,
    input  logic                   in_valid,
    input  logic [63:0][7:0]       w,
    input  logic [511:0]           a,
    input  logic [TW-1:0]          in_tag,
    output logic                   out_valid,
    output logic [15:0][17:0]      quad,
    output logic [TW-1:0]          out_tag
);

  logic [63:0][15:0] prod;
  logic              v1;
  logic [TW-1:0]     t1;

  always_ff @(posedge clk) begin
    v1 <= rst ? 1'b0 : in_valid;
    t1 <= in_tag;
    for (int e = 0; e < 64; e++) prod[e] <= $signed(w[e]) * $signed(a[8*e +: 8]);
  end

  always_ff @(posedge clk) begin
    out_valid <= rst ? 1'b0 : v1;
    out_tag   <= t1;
    for (int q = 0; q < 16; q++) begin
      logic signed [17:0] s;
      s = $signed(prod[4*q]);
      s = s + $signed(prod[4*q+1]);
      s = s + $signed(prod[4*q+2]);
      s = s + $signed(prod[4*q+3]);
      quad[q] <= s;
    end
  end

endmodule
