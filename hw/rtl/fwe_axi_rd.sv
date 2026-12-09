// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_axi_rd: AXI4 read-address issue for one contiguous region per command (docs/m1-hw-integration.md 2.2, 2.3).
// Bursts are INCR, 32-byte beats, length min(BURST, beats left, beats to the next 4 KiB boundary), so no burst
// ever crosses 4 KiB whatever the base. An AR is issued only when every beat it asks for has room in the read
// FIFO: `used` counts beats requested and not yet popped from the FIFO (in flight + stored), and a burst goes out
// only if used + len <= DEPTH. R data therefore never needs backpressure and RREADY is tied high by the caller.
// One ID, in-order data. Per burst: one cycle to compute the length, one to issue (plus ARREADY).
module fwe_axi_rd #(
    parameter int BURST = 64,   // beats, 1..128 (128 = 4 KiB)
    parameter int DEPTH = 512   // read FIFO capacity in beats
) (
    input  logic        clk,
    input  logic        rst,
    // command: one region, byte address 32-byte aligned, length in beats (nonzero)
    input  logic        cmd_valid,
    input  logic [31:0] cmd_addr,
    input  logic [31:0] cmd_beats,
    output logic        cmd_ready,   // idle: every AR of the previous command issued
    // AXI4 read address channel
    output logic [31:0] araddr,
    output logic [7:0]  arlen,
    output logic        arvalid,
    input  logic        arready,
    // accounting
    input  logic        rbeat,       // an R beat arrived (pushed into the FIFO)
    input  logic        pop,         // the FIFO head was consumed
    output logic        ar_fire,     // an AR was accepted this cycle
    output logic        ar_first,    // ... and it is the first AR of its command
    output logic [15:0] inflight     // beats requested and not yet arrived
);

  localparam int CW = $clog2(DEPTH + 129) + 1;

  initial begin
    if (BURST < 1 || BURST > 128) $fatal(1, "fwe_axi_rd: BURST must be 1..128");
    if (DEPTH < BURST) $fatal(1, "fwe_axi_rd: DEPTH must be >= BURST");
  end

  logic [31:0]   addr_q, left_q;
  logic          active, len_ok;
  logic [7:0]    len_q;        // 1..128
  logic [CW-1:0] used;
  logic          first_q, ar_first_q;

  assign cmd_ready = !active;
  assign ar_fire   = arvalid && arready;
  assign ar_first  = ar_fire && ar_first_q;

  wire [7:0] to_4k   = 8'd128 - {1'b0, addr_q[11:5]};   // 1..128
  wire [7:0] lim_b   = (left_q < 32'(BURST)) ? left_q[7:0] : 8'(BURST);
  wire [7:0] len_new = (to_4k < lim_b) ? to_4k : lim_b;
  wire issue = active && len_ok && !arvalid && ((used + CW'(len_q)) <= CW'(DEPTH));

  always_ff @(posedge clk) begin
    if (rst) begin
      active   <= 1'b0;
      len_ok   <= 1'b0;
      arvalid  <= 1'b0;
      used     <= '0;
      inflight <= '0;
    end else begin
      if (ar_fire) arvalid <= 1'b0;
      if (cmd_valid && !active) begin
        addr_q <= {cmd_addr[31:5], 5'd0};
        left_q <= cmd_beats;
        active <= (cmd_beats != 0);
        len_ok <= 1'b0;
        first_q <= 1'b1;
      end else if (active) begin
        if (issue) begin
          arvalid <= 1'b1;
          araddr  <= addr_q;
          arlen   <= len_q - 8'd1;
          ar_first_q <= first_q;
          first_q <= 1'b0;
          addr_q  <= addr_q + {19'd0, len_q, 5'd0};
          left_q  <= left_q - 32'(len_q);
          len_ok  <= 1'b0;
          if (left_q == 32'(len_q)) active <= 1'b0;
        end else if (!len_ok) begin
          len_q  <= len_new;
          len_ok <= 1'b1;
        end
      end
      used     <= used + (issue ? CW'(len_q) : CW'(0)) - (pop ? CW'(1) : CW'(0));
      inflight <= inflight + (issue ? 16'(len_q) : 16'd0) - (rbeat ? 16'd1 : 16'd0);
    end
  end

endmodule
