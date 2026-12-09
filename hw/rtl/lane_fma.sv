// SPDX-License-Identifier: GPL-3.0-only
//
// lane_fma: the float accumulation of the AVX2 order, acc[slot][k] = fma(D, float(L[k]), acc[slot][k]).
// One finished block (8 lanes) arrives at most every 4 cycles; its lanes are issued on two fp32_fma units over
// 4 cycles (lanes 2i and 2i+1 in cycle i). R row slots are interleaved per super-block, so a given
// (slot, lane) is revisited no sooner than 4*R cycles later; LAT must be below that.
// On the first super-block of a row the old accumulator is replaced by +0.0 (the CPU's setzero).
// On the last super-block the FMA results are also sent out as row lanes (pairs, idx 0..3).
module lane_fma #(
    parameter int R   = 4,
    parameter int LAT = 10
) (
    input  logic               clk,
    input  logic               rst,
    input  logic               blk_valid,
    input  logic [7:0][31:0]   Lf,        // lane values as fp32 (exact)
    input  logic [31:0]        D,
    input  logic [$clog2(R)-1:0] slot,
    input  logic               first_sb,
    input  logic               last_sb,
    output logic               pair_valid,
    output logic [1:0]         pair_idx,
    output logic [31:0]        pair_lo,   // lane 2*idx
    output logic [31:0]        pair_hi,   // lane 2*idx+1
    output logic               special,
    output logic               err_overlap
);

  localparam int SW = $clog2(R);

  // Captured block and issue counter.
  logic [7:0][31:0] l_q;
  logic [31:0]      d_q;
  logic [SW-1:0]    slot_q;
  logic             first_q, last_q;
  logic [2:0]       cnt;  // 4 = idle

  always_ff @(posedge clk) begin
    if (rst) begin
      cnt <= 3'd4;
      err_overlap <= 1'b0;
    end else begin
      if (blk_valid) begin
        if (cnt < 3'd3) err_overlap <= 1'b1;  // a new block before the previous one was fully issued
        l_q     <= Lf;
        d_q     <= D;
        slot_q  <= slot;
        first_q <= first_sb;
        last_q  <= last_sb;
        cnt     <= 3'd0;
      end else if (cnt != 3'd4) begin
        cnt <= cnt + 3'd1;
      end
    end
  end

  wire       issue = (cnt != 3'd4);
  wire [1:0] ii    = cnt[1:0];

  // Accumulators (distributed RAM in synthesis).
  logic [31:0] acc [R*8];

  wire [31:0] c_lo = first_q ? 32'd0 : acc[slot_q*8 + 2*ii];
  wire [31:0] c_hi = first_q ? 32'd0 : acc[slot_q*8 + 2*ii + 1];

  // Tag pipeline alongside the FMA latency.
  typedef struct packed {
    logic [SW-1:0] slot;
    logic [1:0]    idx;
    logic          last;
  } tag_t;
  tag_t tpipe [LAT];

  always_ff @(posedge clk) begin
    tpipe[0] <= '{slot: slot_q, idx: ii, last: last_q};
    for (int i = 1; i < LAT; i++) tpipe[i] <= tpipe[i-1];
  end

  logic        v_lo, v_hi, sp_lo, sp_hi;
  logic [31:0] y_lo, y_hi;

  fp32_fma #(.LAT(LAT)) u_fma_lo (
    .clk(clk), .rst(rst), .in_valid(issue), .a(d_q), .b(l_q[2*ii]), .c(c_lo),
    .out_valid(v_lo), .y(y_lo), .special(sp_lo));
  fp32_fma #(.LAT(LAT)) u_fma_hi (
    .clk(clk), .rst(rst), .in_valid(issue), .a(d_q), .b(l_q[2*ii+1]), .c(c_hi),
    .out_valid(v_hi), .y(y_hi), .special(sp_hi));

  tag_t to;
  assign to = tpipe[LAT-1];

  always_ff @(posedge clk) begin
    if (v_lo) begin
      acc[to.slot*8 + 2*to.idx]     <= y_lo;
      acc[to.slot*8 + 2*to.idx + 1] <= y_hi;
    end
  end

  assign pair_valid = v_lo & to.last;
  assign pair_idx   = to.idx;
  assign pair_lo    = y_lo;
  assign pair_hi    = y_hi;
  assign special    = sp_lo | sp_hi;

  initial begin
    if (LAT >= 4 * R) $fatal(1, "lane_fma: LAT (%0d) must be below 4*R (%0d)", LAT, 4 * R);
  end

endmodule
