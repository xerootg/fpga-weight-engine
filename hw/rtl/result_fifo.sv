// SPDX-License-Identifier: GPL-3.0-only
//
// result_fifo: synchronous FIFO of fp32 row results with tlast, AXI4-Stream output (first-word fall-through).
// No overflow handling: the producer reserves space before it starts a row group (credit in fwe_dot_top).
module result_fifo #(
    parameter int DEPTH = 512
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        push,
    input  logic [31:0] push_data,
    input  logic        push_last,
    output logic [31:0] m_tdata,
    output logic        m_tvalid,
    input  logic        m_tready,
    output logic        m_tlast,
    output logic        overflow
);

  localparam int AW = $clog2(DEPTH);

  // Pointers wrap by overflowing AW bits, so DEPTH must be a power of two (and at least 2 for the wrap bit).
  initial begin
    if (DEPTH < 2 || (DEPTH & (DEPTH - 1)) != 0) $fatal(1, "result_fifo: DEPTH must be a power of two >= 2");
  end

  logic [32:0] mem [DEPTH];
  logic [AW:0] wp, rp;

  wire empty = (wp == rp);
  wire full  = (wp[AW] != rp[AW]) && (wp[AW-1:0] == rp[AW-1:0]);
  wire pop   = m_tvalid & m_tready;

  assign m_tvalid = ~empty;
  assign {m_tlast, m_tdata} = mem[rp[AW-1:0]];

  always_ff @(posedge clk) begin
    if (rst) begin
      wp <= '0;
      rp <= '0;
      overflow <= 1'b0;
    end else begin
      if (push) begin
        if (full) overflow <= 1'b1;
        mem[wp[AW-1:0]] <= {push_last, push_data};
        wp <= wp + 1'b1;
      end
      if (pop) rp <= rp + 1'b1;
    end
  end

endmodule
