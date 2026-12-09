// SPDX-License-Identifier: GPL-3.0-only
// Shared helpers for the IQ4_XS x Q8_K pipeline: exact format conversions and the IQ4_NL table.
package fwe_pkg;

  // kvalues_iq4nl from ggml-common.h
  function automatic logic signed [7:0] kvalue(input logic [3:0] idx);
    case (idx)
      4'd0:  kvalue = -8'sd127;
      4'd1:  kvalue = -8'sd104;
      4'd2:  kvalue = -8'sd83;
      4'd3:  kvalue = -8'sd65;
      4'd4:  kvalue = -8'sd49;
      4'd5:  kvalue = -8'sd35;
      4'd6:  kvalue = -8'sd22;
      4'd7:  kvalue = -8'sd10;
      4'd8:  kvalue = 8'sd1;
      4'd9:  kvalue = 8'sd13;
      4'd10: kvalue = 8'sd25;
      4'd11: kvalue = 8'sd38;
      4'd12: kvalue = 8'sd53;
      4'd13: kvalue = 8'sd69;
      4'd14: kvalue = 8'sd89;
      default: kvalue = 8'sd113;
    endcase
  endfunction

  // IEEE binary16 to binary32, exact (subnormals normalized, Inf/NaN kept).
  function automatic logic [31:0] fp16_to_fp32(input logic [15:0] h);
    logic       s;
    logic [4:0] e;
    logic [9:0] m;
    logic [9:0] mn;
    int         p;
    s = h[15];
    e = h[14:10];
    m = h[9:0];
    if (e == 5'd31) begin
      fp16_to_fp32 = {s, 8'hff, m, 13'd0};
    end else if (e == 5'd0) begin
      if (m == 10'd0) begin
        fp16_to_fp32 = {s, 31'd0};
      end else begin
        p = 0;
        for (int i = 0; i < 10; i++) if (m[i]) p = i;
        mn = m << (10 - p);  // drops the leading one
        fp16_to_fp32 = {s, 8'(p + 103), mn, 13'd0};
      end
    end else begin
      fp16_to_fp32 = {s, 8'({3'd0, e} + 8'd112), m, 13'd0};
    end
  endfunction

  // Signed integer (|x| < 2^24) to binary32, exact.
  function automatic logic [31:0] int25_to_fp32(input logic signed [24:0] x);
    logic        s;
    logic [24:0] mag;
    logic [24:0] mn;
    int          p;
    s   = x[24];
    mag = s ? 25'(-x) : 25'(x);
    if (mag == 25'd0) begin
      int25_to_fp32 = 32'd0;
    end else begin
      p = 0;
      for (int i = 0; i < 25; i++) if (mag[i]) p = i;
      mn = mag << (24 - p);  // leading one at bit 24
      int25_to_fp32 = {s, 8'(p + 127), mn[23:1]};
    end
  endfunction

endpackage
