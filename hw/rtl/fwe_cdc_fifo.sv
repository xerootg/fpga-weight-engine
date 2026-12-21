// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_cdc_fifo: dual-clock FIFO for the array(333 MHz) <-> tail(666 MHz) boundary, M2 study 4.
// Binary pointers with gray-coded crossing and 2-FF synchronizers in both directions, LUTRAM
// storage. This module is the go/no-go area measurement for the CDC; the design instantiates it
// once per direction (operands into the tail, lane accumulators back at row end).
module fwe_cdc_fifo #(
    parameter int W = 256,  // operand width
    parameter int D = 16    // depth, power of two
) (
    input  logic         wclk,
    input  logic         wrst,
    input  logic         wvalid,
    output logic         wready,
    input  logic [W-1:0] wdata,
    input  logic         rclk,
    input  logic         rrst,
    input  logic         rready,
    output logic         rvalid,
    output logic [W-1:0] rdata
);
  localparam int AW = $clog2(D);       // address bits
  localparam int PW = AW + 1;          // pointer bits (one extra for full/empty distinction)

  logic [W-1:0] mem [D];
  logic [PW-1:0] wbin, rbin;
  logic [PW-1:0] wgray, rgray;
  logic [PW-1:0] rgray_w1, rgray_w2;   // read pointer synced into the write domain
  logic [PW-1:0] wgray_r1, wgray_r2;   // write pointer synced into the read domain
  logic [PW-1:0] wgray_next, rgray_next;
  logic full, empty;

  function automatic logic [PW-1:0] gray(input logic [PW-1:0] b);
    return b ^ (b >> 1);
  endfunction

  assign wgray_next = gray(wbin + 1'b1);
  assign rgray_next = gray(rbin + 1'b1);
  assign full  = wgray_next == {~rgray_w2[PW-1:PW-2], rgray_w2[PW-3:0]};
  assign empty = wgray_r2 == rgray;

  assign wready = ~full;
  assign rvalid = ~empty;
  assign rdata  = mem[rbin[AW-1:0]];

  always_ff @(posedge wclk) begin
    if (wrst) begin
      wbin  <= '0;
      wgray <= '0;
    end else begin
      wbin  <= wbin + (wvalid & ~full);
      wgray <= wgray_next;
      if (wvalid && !full) mem[wbin[AW-1:0]] <= wdata;
    end
    rgray_w1 <= rgray;
    rgray_w2 <= rgray_w1;
  end

  always_ff @(posedge rclk) begin
    if (rrst) begin
      rbin  <= '0;
      rgray <= '0;
      rdata <= '0;
    end else begin
      rbin  <= rbin + (rvalid & rready);
      rgray <= rgray_next;
      if (rvalid && rready) rdata <= mem[rbin[AW-1:0]];
    end
    wgray_r1 <= wgray;
    wgray_r2 <= wgray_r1;
  end
endmodule
