// SPDX-License-Identifier: GPL-3.0-only
//
// lane_accum: integer lane sums of one super-block, exactly as the AVX2 kernel forms them:
//   L[k] = sum over chunks c = 0..3 of (ls0_c * quad_c[k] + ls1_c * quad_c[8+k])
// where ls0_c, ls1_c are the signed scales (ls - 32) of sub-blocks 2c and 2c+1.
// |L| <= 8 * 32 * 4 * 127 * 127 = 16,516,096 < 2^24, so 25 signed bits are exact.
// Words of one block arrive in order cidx 0..3 (gaps allowed); blk_valid pulses with the finished L after cidx 3.
// Three register stages: scale products, their sum, then the per-block accumulator (the only loop, one add).
module lane_accum #(
    parameter int TW = 1
) (
    input  logic                  clk,
    input  logic                  rst,
    input  logic                  in_valid,
    input  logic [15:0][17:0]     quad,
    input  logic signed [6:0]     ls0,
    input  logic signed [6:0]     ls1,
    input  logic [1:0]            cidx,
    input  logic [TW-1:0]         in_tag,
    output logic                  blk_valid,
    output logic [7:0][24:0]      L,
    output logic [TW-1:0]         out_tag
);

  // Stage 1: products. |quad * ls| <= 64,516 * 32 < 2^21, 22 signed bits.
  logic                    v1, v2;
  logic [1:0]              c1, c2;
  logic [TW-1:0]           t1, t2;
  logic [7:0][21:0]        p0, p1;
  // Stage 2: the chunk's contribution to each lane, |s| <= 2 * 64,516 * 32 < 2^22.
  logic [7:0][22:0]        s2;
  // Stage 3: accumulator.
  logic [7:0][24:0]        acc;

  always_ff @(posedge clk) begin
    v1 <= rst ? 1'b0 : in_valid;
    c1 <= cidx;
    t1 <= in_tag;
    for (int k = 0; k < 8; k++) begin
      p0[k] <= 22'($signed(quad[k]) * ls0);
      p1[k] <= 22'($signed(quad[8+k]) * ls1);
    end

    v2 <= rst ? 1'b0 : v1;
    c2 <= c1;
    t2 <= t1;
    for (int k = 0; k < 8; k++) s2[k] <= 23'($signed(p0[k]) + $signed(p1[k]));

    blk_valid <= rst ? 1'b0 : (v2 && c2 == 2'd3);
    if (v2) begin
      for (int k = 0; k < 8; k++) begin
        logic signed [24:0] sum;
        sum = ((c2 == 2'd0) ? 25'sd0 : $signed(acc[k])) + 25'($signed(s2[k]));
        acc[k] <= sum;
        if (c2 == 2'd3) L[k] <= sum;
      end
      if (c2 == 2'd3) out_tag <= t2;
    end
  end

endmodule
