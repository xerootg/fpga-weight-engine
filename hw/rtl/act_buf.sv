// SPDX-License-Identifier: GPL-3.0-only
//
// act_buf: ping-pong Q8_K activation buffer.
// qs: 2 buffers x 512 entries x 512 bits (64 int8 activations per entry; entry 4*j + c holds activations
// 256*j + 64*c .. +63, byte 0 in bits 7:0). Infers 16 x RAMB36 (1024 x 32 each) in synthesis.
// d:  2 buffers x 128 fp32 super-block scales.
// Reads have a 2-cycle latency (memory register + output register). Single clock: the AXI wrapper fills it from
// DDR4 in the same clock domain (docs/m1-hw-integration.md section 3.1).
module act_buf (
    input  logic         clk,
    input  logic         wr_en,
    input  logic         wr_buf,
    input  logic [8:0]   wr_addr,
    input  logic [511:0] wr_data,
    input  logic         wd_en,
    input  logic         wd_buf,
    input  logic [6:0]   wd_addr,
    input  logic [31:0]  wd_data,
    input  logic         rd_buf,
    input  logic [8:0]   rd_addr,
    input  logic [6:0]   rd_daddr,
    output logic [511:0] rd_qs,
    output logic [31:0]  rd_d
);

  (* ram_style = "block" *) logic [511:0] qs_mem [1024];
  (* ram_style = "distributed" *) logic [31:0] d_mem [256];

  logic [511:0] qs_r;
  logic [31:0]  d_r;

  always_ff @(posedge clk) begin
    if (wr_en) qs_mem[{wr_buf, wr_addr}] <= wr_data;
    if (wd_en) d_mem[{wd_buf, wd_addr}] <= wd_data;
    qs_r  <= qs_mem[{rd_buf, rd_addr}];
    d_r   <= d_mem[{rd_buf, rd_daddr}];
    rd_qs <= qs_r;
    rd_d  <= d_r;
  end

endmodule
