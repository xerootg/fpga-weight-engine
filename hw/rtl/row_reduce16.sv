// SPDX-License-Identifier: GPL-3.0-only
//
// row_reduce16: one shared row_reduce serving up to NC columns through a FIFO arbiter.
// Milestone 2 de-risk step: the K=64 core shares fp32 tail hardware; find-the-win §3.8 says a row_reduce can
// serve about ten columns. This module measures what one instance plus its arbiter costs and whether it closes
// 333 MHz out of context.
//
// Columns arrive in service order (the in-order FMA pool completes columns in order). A pending column holds
// its eight lane accumulators and its tag; the arbiter drains the oldest column as four back-to-back pairs into
// one row_reduce instance (which accepts a pair every cycle and takes a 4-pair burst per column; its col[]
// buffer decouples bursts, so a 1-cycle gap between columns is harmless). Results leave in service order,
// tagged. `special` is the shared instance's flag.
//
// Flow control is by contract, not backpressure: the upstream FMA pool delivers at most NC columns per row
// window (one column per 5120/(64*eta) / (NC/64) ... in the K=64 core: 16 columns per ~187-cycle row), and the
// arbiter drains one column every at most 6 cycles, so 16 pending entries never overflow. `col_ovr` is a sticky
// error flag if the contract is violated, in the style of the engine's ERR_SPECIAL.
//
// The pending store is distributed RAM (NC x 256b data + NC x DWb tags, combinational read).
module row_reduce16 #(
    parameter int LAT = 13,
    parameter int NC  = 16,   // columns served by this instance
    parameter int DW  = 16    // tag width
) (
    input  logic        clk,
    input  logic        rst,
    // column input: one column of eight fp32 lane accumulators per cycle, in service order
    input  logic        col_valid,
    input  logic [DW-1:0] col_tag,
    input  logic [255:0] lanes,   // lane i at [32*i +: 32]
    // result output: one per cycle at most, in service order, data and tag stable at the valid edge
    output logic        res_valid,
    output logic [DW-1:0] res_tag,
    output logic [31:0] res,
    output logic        special,
    output logic        col_ovr   // sticky: more than NC columns arrived undrained
);

  // Pending store: FIFO of columns, distributed RAM with combinational read.
  logic [255:0] mem [NC];
  logic [DW-1:0] tmem [NC];
  logic [3:0]   wr_ptr, rd_ptr;
  logic [5:0]   count;          // 0..NC
  logic         draining;       // a column's four pairs are being emitted
  logic [1:0]   pair_cnt;
  logic [3:0]   pend_sel;
  logic         ovr;
  logic         rr_valid;       // the shared instance's raw result valid
  logic [31:0]  rr_res;
  logic         res_vq;         // one-cycle-delayed valid: data and tag leave together
  logic [31:0]  res_q;
  logic [DW-1:0] tag_q;

  wire full        = (count == 6'(NC));
  wire wr_en       = col_valid && !full;
  wire drain_start = !draining && (count != 6'd0);

  always_ff @(posedge clk) begin
    if (rst) begin
      wr_ptr <= '0;
      rd_ptr <= '0;
      count  <= '0;
      ovr    <= 1'b0;
    end else begin
      if (wr_en) begin
        mem[wr_ptr]  <= lanes;
        tmem[wr_ptr] <= col_tag;
        wr_ptr       <= wr_ptr + 4'd1;
      end
      if (col_valid && full) ovr <= 1'b1;   // contract violation: sticky
      if (drain_start) rd_ptr <= rd_ptr + 4'd1;
      count <= count + 6'(wr_en) - 6'(drain_start);
    end
  end
  assign col_ovr = ovr;

  // Drain FSM: when idle and a column waits, latch its slot; the next four cycles emit its pairs.
  // Cadence constraint (from row_reduce's issue counter): a burst's pair 3 must land at least 4 cycles after
  // the previous burst's pair 3. This FSM drains one column per 5 cycles, so it holds with one cycle of margin.
  always_ff @(posedge clk) begin
    if (rst) begin
      draining <= 1'b0;
      pair_cnt <= '0;
      pend_sel <= '0;
    end else if (drain_start) begin
      draining <= 1'b1;
      pair_cnt <= '0;
      pend_sel <= rd_ptr;
    end else if (draining && pair_cnt == 2'd3) begin
      draining <= 1'b0;
    end else if (draining) begin
      pair_cnt <= pair_cnt + 2'd1;
    end
  end

  wire [255:0] pend_word  = mem[pend_sel];
  wire         pair_valid = draining;
  wire [1:0]   pair_idx   = pair_cnt;
  wire [31:0]  pair_lo    = pend_word[64 * pair_cnt +: 32];
  wire [31:0]  pair_hi    = pend_word[64 * pair_cnt + 32 +: 32];

  // Tag FIFO: pushed when a column's drain starts, popped when its result leaves.
  logic [DW-1:0] tfifo [NC];
  logic [3:0]    twr_ptr, trd_ptr;
  logic [5:0]    tcount;
  always_ff @(posedge clk) begin
    if (rst) begin
      twr_ptr <= '0;
      trd_ptr <= '0;
      tcount  <= '0;
    end else begin
      if (drain_start) begin
        tfifo[twr_ptr] <= tmem[rd_ptr];
        twr_ptr        <= twr_ptr + 4'd1;
      end
      if (res_vq) trd_ptr <= trd_ptr + 4'd1;
      tcount <= tcount + 6'(drain_start) - 6'(res_vq);
    end
  end

  // The shared instance.
  row_reduce #(.LAT(LAT)) u_rr (
    .clk(clk), .rst(rst),
    .pair_valid(pair_valid),
    .pair_idx(pair_idx),
    .pair_lo(pair_lo),
    .pair_hi(pair_hi),
    .res_valid(rr_valid),
    .res(rr_res),
    .special(special)
  );

  // One-cycle output register: the result and its tag leave together, both stable at res_valid, so a consumer
  // sampling res/res_tag at the valid edge sees this column's pair (the tag is captured one cycle early from
  // the FIFO read pointer, which pops on the delayed valid to stay 1:1 with the pushes).
  always_ff @(posedge clk) begin
    if (rst) begin
      res_vq <= 1'b0;
      res_q  <= '0;
      tag_q  <= '0;
    end else begin
      res_vq <= rr_valid;
      res_q  <= rr_res;
      if (rr_valid) tag_q <= tfifo[trd_ptr];
    end
  end
  assign res_valid = res_vq;
  assign res       = res_q;
  assign res_tag   = tag_q;

endmodule
