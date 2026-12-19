// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_axi_rd: AXI4 read-address issue for one contiguous region per command (docs/m1-hw-integration.md 2.2, 2.3).
// Bursts are INCR, 32-byte beats, length min(BURST, beats left, beats to the next 4 KiB boundary), so no burst
// ever crosses 4 KiB whatever the base. An AR is issued only when every beat it asks for has room in the read
// FIFO: `used` counts beats requested and not yet popped from the FIFO (in flight + stored), and a burst goes out
// only if used + len <= DEPTH. R data therefore never needs backpressure and RREADY is tied high by the caller.
// One ID, in-order data. Per burst: one cycle to compute the length, one to issue (plus ARREADY).
// R beat checks: a beat that arrives while no read is outstanding (left over from before a reset) is not accepted
// (`accept` low, so the caller drops it) and pulses `err_stray`; RLAST is checked against the length of the burst
// it belongs to (a queue of the issued ARLEN values, LQ entries, which also caps the ARs in flight) and a mismatch
// pulses `err_rlast`.
module fwe_axi_rd #(
    parameter int BURST = 64,   // beats, 1..128 (128 = 4 KiB)
    parameter int DEPTH = 512,  // read FIFO capacity in beats
    parameter int LQ    = 32    // ARs in flight, at most (burst length queue for the RLAST check)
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
    input  logic        rbeat,       // RVALID (RREADY is tied high)
    input  logic        rlast,       // RLAST
    output logic        accept,      // the beat belongs to an outstanding read: push it into the FIFO
    output logic        err_stray,   // pulse: an R beat with no read outstanding (dropped)
    output logic        err_rlast,   // pulse: RLAST does not match the burst length
    input  logic        pop,         // the FIFO head was consumed
    output logic        ar_fire,     // an AR was accepted this cycle
    output logic        ar_first,    // ... and it is the first AR of its command
    output logic        credit_stall,// an AR burst length is ready, waiting on FIFO credit or LQ room
    output logic [15:0] inflight     // beats of accepted ARs not yet arrived
);

  localparam int CW = $clog2(DEPTH + 129) + 1;
  localparam int QW = $clog2(LQ);

  initial begin
    if (BURST < 1 || BURST > 128) $fatal(1, "fwe_axi_rd: BURST must be 1..128");
    if (DEPTH < BURST) $fatal(1, "fwe_axi_rd: DEPTH must be >= BURST");
    if (LQ < 2 || (LQ & (LQ - 1)) != 0) $fatal(1, "fwe_axi_rd: LQ must be a power of two >= 2");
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
  // burst length queue: ARLEN of every issued AR whose last beat has not arrived
  logic [7:0]  lq_mem [LQ];
  logic [QW:0] lq_wp, lq_rp;
  logic [7:0]  r_beat;          // beat index inside the current burst
  logic        inflight_nz;     // inflight != 0 (registered)
  wire         lq_full = (lq_wp[QW] != lq_rp[QW]) && (lq_wp[QW-1:0] == lq_rp[QW-1:0]);
  wire  [7:0]  lq_head = lq_mem[lq_rp[QW-1:0]];
  wire         r_end = (r_beat == lq_head);

  wire issue = active && len_ok && !arvalid && !lq_full && ((used + CW'(len_q)) <= CW'(DEPTH));
  assign credit_stall = active && len_ok && !arvalid && (lq_full || ((used + CW'(len_q)) > CW'(DEPTH)));
  assign accept = rbeat && inflight_nz;
  // counted from the AR handshake, not from issue: an R beat while the first AR still waits for ARREADY is stray
  wire [15:0] inflight_next = inflight + (ar_fire ? 16'(arlen) + 16'd1 : 16'd0) - (accept ? 16'd1 : 16'd0);

  always_ff @(posedge clk) begin
    if (issue) lq_mem[lq_wp[QW-1:0]] <= len_q - 8'd1;
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      active   <= 1'b0;
      len_ok   <= 1'b0;
      arvalid  <= 1'b0;
      used     <= '0;
      inflight <= '0;
      inflight_nz <= 1'b0;
      lq_wp    <= '0;
      lq_rp    <= '0;
      r_beat   <= '0;
      err_stray <= 1'b0;
      err_rlast <= 1'b0;
    end else begin
      err_stray <= rbeat && !inflight_nz;
      err_rlast <= accept && (rlast != r_end);
      if (issue) lq_wp <= lq_wp + 1'b1;
      if (accept) begin
        if (r_end) begin
          lq_rp  <= lq_rp + 1'b1;
          r_beat <= '0;
        end else begin
          r_beat <= r_beat + 8'd1;
        end
      end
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
      inflight <= inflight_next;
      inflight_nz <= (inflight_next != 16'd0);
    end
  end

endmodule
