// SPDX-License-Identifier: GPL-3.0-only
//
// lane_accum: integer lane sums of one super-block, exactly as the AVX2 kernel forms them:
//   L[k] = sum over chunks c = 0..3 of (ls0_c * quad_c[k] + ls1_c * quad_c[8+k])
// where ls0_c, ls1_c are the signed scales (ls - 32) of sub-blocks 2c and 2c+1.
// |L| <= 8 * 32 * 4 * 127 * 127 = 16,516,096 < 2^24, so 25 signed bits are exact.
// Words of one block arrive in order cidx 0..3 (gaps allowed); blk_valid pulses with the finished L after cidx 3.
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

  logic [7:0][24:0] acc;

  always_ff @(posedge clk) begin
    blk_valid <= rst ? 1'b0 : (in_valid && cidx == 2'd3);
    if (in_valid) begin
      for (int k = 0; k < 8; k++) begin
        logic signed [24:0] c, base;
        c = $signed(quad[k]) * ls0;
        c = c + $signed(quad[8+k]) * ls1;
        base = (cidx == 2'd0) ? 25'sd0 : $signed(acc[k]);
        acc[k] <= base + c;
        if (cidx == 2'd3) L[k] <= base + c;
      end
      if (cidx == 2'd3) out_tag <= in_tag;
    end
  end

endmodule
