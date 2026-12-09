// SPDX-License-Identifier: GPL-3.0-only
//
// iq4xs_realign: 256-bit beat stream to IQ4_XS block words.
//
// Blocks are 136 bytes, so they start at byte offsets 0, 8, 16, 24 (mod 32) inside each 17-beat group; the
// gearbox therefore works on 64-bit lanes. Each block is emitted as four words:
//   cidx 0: hdr = bytes 0..7 (d, scales_h, scales_l), chunk = qs bytes 0..31   (5 lanes)
//   cidx 1..3: chunk = qs bytes 32*cidx .. 32*cidx+31                           (4 lanes)
// The lane buffer holds up to 12 lanes (3 beats). A beat is accepted whenever at most 8 lanes remain after this
// cycle's output, so the input is never throttled by the gearbox itself when the output is ready every cycle.
// `clear` empties the buffer and restarts at cidx 0 (job start).
module iq4xs_realign (
    input  logic         clk,
    input  logic         rst,
    input  logic         clear,
    input  logic         in_en,     // allow input (job active, beats remaining)
    input  logic [255:0] s_tdata,
    input  logic         s_tvalid,
    output logic         s_tready,
    output logic [63:0]  hdr,
    output logic [255:0] chunk,
    output logic [1:0]   cidx,
    output logic         valid,
    input  logic         ready
);

  localparam int NL = 12;

  logic [63:0] buf_q [NL];
  logic [3:0]  n_q;
  logic [1:0]  cidx_q;

  wire [3:0] need = (cidx_q == 2'd0) ? 4'd5 : 4'd4;
  assign valid = (n_q >= need);
  wire fire_out = valid & ready;
  wire [3:0] n_mid = fire_out ? (n_q - need) : n_q;
  assign s_tready = in_en & (n_mid <= 4'd8);
  wire fire_in = s_tvalid & s_tready;

  assign cidx  = cidx_q;
  assign hdr   = buf_q[0];
  assign chunk = (cidx_q == 2'd0) ? {buf_q[4], buf_q[3], buf_q[2], buf_q[1]}
                                  : {buf_q[3], buf_q[2], buf_q[1], buf_q[0]};

  always_ff @(posedge clk) begin
    if (rst || clear) begin
      n_q    <= 4'd0;
      cidx_q <= 2'd0;
    end else begin
      // Shift out consumed lanes, then append the new beat at position n_mid.
      for (int i = 0; i < NL; i++) begin
        logic [63:0] nv;
        int src;
        src = i + (fire_out ? int'(need) : 0);
        nv  = (src < NL) ? buf_q[src] : 64'd0;
        if (fire_in && i >= int'(n_mid) && i < int'(n_mid) + 4) nv = s_tdata[64*(i-int'(n_mid)) +: 64];
        buf_q[i] <= nv;
      end
      n_q <= n_mid + (fire_in ? 4'd4 : 4'd0);
      if (fire_out) cidx_q <= cidx_q + 2'd1;
    end
  end

endmodule
