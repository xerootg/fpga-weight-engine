// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_rd_fifo: synchronous first-word-fall-through FIFO for the DDR4 read data (docs/m1-hw-integration.md 2.3).
// The memory read is registered into `dout`, so the storage maps to block RAM with its output register used as
// the head-of-queue register. Capacity is DEPTH + 1 (DEPTH in memory plus the head register); the reader's
// credit counts against DEPTH only. No overflow protection: `overflow` is a sticky error for an invariant that
// the reader's credit rule guarantees.
module fwe_rd_fifo #(
    parameter int W     = 256,
    parameter int DEPTH = 512
) (
    input  logic         clk,
    input  logic         rst,
    input  logic         push,
    input  logic [W-1:0] din,
    input  logic         pop,      // only while dvalid
    output logic [W-1:0] dout,
    output logic         dvalid,
    output logic         overflow
);

  localparam int AW = $clog2(DEPTH);

  initial begin
    if (DEPTH < 2 || (DEPTH & (DEPTH - 1)) != 0) $fatal(1, "fwe_rd_fifo: DEPTH must be a power of two >= 2");
  end

  (* ram_style = "block" *) logic [W-1:0] mem [DEPTH];
  logic [AW:0] wp, rp;

  wire mem_empty = (wp == rp);
  wire mem_full  = (wp[AW] != rp[AW]) && (wp[AW-1:0] == rp[AW-1:0]);
  wire load      = !mem_empty && (!dvalid || pop);

  always_ff @(posedge clk) begin
    if (push) mem[wp[AW-1:0]] <= din;
    if (load) dout <= mem[rp[AW-1:0]];
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      wp <= '0;
      rp <= '0;
      dvalid <= 1'b0;
      overflow <= 1'b0;
    end else begin
      if (push) begin
        wp <= wp + 1'b1;
        if (mem_full) overflow <= 1'b1;
      end
      if (load) rp <= rp + 1'b1;
      if (load) dvalid <= 1'b1;
      else if (pop) dvalid <= 1'b0;
    end
  end

endmodule
