// SPDX-License-Identifier: GPL-3.0-only
//
// iq4xs_decode: one block word (header + 32 qs bytes) to 64 int8 weights, two signed sub-block scales and the
// fp32 super-block scale. Two register stages, so the outputs line up with act_buf's 2-cycle read.
//
// Chunk cidx covers sub-blocks 2*cidx and 2*cidx+1. Byte i (0..15) of the chunk holds element i (low nibble) and
// element 16+i (high nibble) of sub-block 2*cidx; bytes 16..31 do the same for sub-block 2*cidx+1. Output w[e],
// e = 0..63, is in natural element order: weight 64*cidx + e of the super-block.
// Header fields (cidx 0 only): bits 15:0 d (fp16), 31:16 scales_h, 63:32 scales_l. They are held for cidx 1..3.
module iq4xs_decode #(
    parameter int TW = 1  // pass-through tag width
) (
    input  logic                    clk,
    input  logic                    rst,
    input  logic                    in_valid,
    input  logic [63:0]             hdr,
    input  logic [255:0]            chunk,
    input  logic [1:0]              cidx,
    input  logic [TW-1:0]           in_tag,
    output logic                    out_valid,
    output logic [63:0][7:0]        w,        // signed int8 each
    output logic signed [6:0]       ls0,      // ls - 32 of sub-block 2*cidx
    output logic signed [6:0]       ls1,      // ls - 32 of sub-block 2*cidx+1
    output logic [31:0]             d32,
    output logic [1:0]              out_cidx,
    output logic [TW-1:0]           out_tag
);
  import fwe_pkg::*;

  // Stage 1: register the word; hold header fields.
  logic           v1;
  logic [255:0]   ch1;
  logic [1:0]     c1;
  logic [TW-1:0]  t1;
  logic [15:0]    sh_hold, d_hold;
  logic [31:0]    sl_hold;

  always_ff @(posedge clk) begin
    v1  <= rst ? 1'b0 : in_valid;
    ch1 <= chunk;
    c1  <= cidx;
    t1  <= in_tag;
    if (in_valid && cidx == 2'd0) begin
      d_hold  <= hdr[15:0];
      sh_hold <= hdr[31:16];
      sl_hold <= hdr[63:32];
    end
  end

  // Stage 2: table lookup, scale bits, fp16 -> fp32.
  logic [63:0][7:0] w_c;
  always_comb begin
    for (int i = 0; i < 16; i++) begin
      w_c[i]      = kvalue(ch1[8*i +: 4]);
      w_c[16 + i] = kvalue(ch1[8*i + 4 +: 4]);
      w_c[32 + i] = kvalue(ch1[8*(16 + i) +: 4]);
      w_c[48 + i] = kvalue(ch1[8*(16 + i) + 4 +: 4]);
    end
  end

  wire [7:0] sl_byte = sl_hold[8*c1 +: 8];
  wire [5:0] ls0_u = {sh_hold[4*c1 +: 2], sl_byte[3:0]};
  wire [5:0] ls1_u = {sh_hold[4*c1 + 2 +: 2], sl_byte[7:4]};

  always_ff @(posedge clk) begin
    out_valid <= rst ? 1'b0 : v1;
    w         <= w_c;
    ls0       <= $signed({1'b0, ls0_u}) - 7'sd32;
    ls1       <= $signed({1'b0, ls1_u}) - 7'sd32;
    d32       <= fp16_to_fp32(d_hold);
    out_cidx  <= c1;
    out_tag   <= t1;
  end

endmodule
