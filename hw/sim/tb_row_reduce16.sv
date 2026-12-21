// SPDX-License-Identifier: GPL-3.0-only
//
// Smoke test for row_reduce16: columns with exact dyadic lane values (powers of two), delivered at the FMA
// pool's real cadence (one column per ~12 cycles, bursts kept inside the 16-per-window contract).
// Every add in the AVX2 tree of exact powers of two is exact, so the expected result is known bit-exactly:
// column k has lanes 2^i x 2^e (e = k % 7, i = 0..7) and reduces to 255 x 2^e.
`timescale 1ns/1ps
module tb_row_reduce16;
  logic clk = 1'b0;
  always #1.5 clk = ~clk;  // 333 MHz

  logic        rst;
  logic        col_valid = 1'b0;
  logic [15:0] col_tag;
  logic [255:0] lanes;
  logic res_valid, special, col_ovr;
  logic [15:0] res_tag;
  logic [31:0] res;

  row_reduce16 #(.LAT(13), .NC(16), .DW(16)) dut (
    .clk(clk), .rst(rst),
    .col_valid(col_valid), .col_tag(col_tag), .lanes(lanes),
    .res_valid(res_valid), .res_tag(res_tag), .res(res), .special(special),
    .col_ovr(col_ovr));

  function automatic logic [255:0] lanes_of(input int k);
    int e = k % 7;
    lanes_of = '0;
    for (int i = 0; i < 8; i++) lanes_of[32*i +: 32] = 32'((i + e + 127) << 23);
  endfunction
  // 255 x 2^e: mantissa 255 (0x7f00000), exponent e+7.
  function automatic logic [31:0] expect_of(input int k);
    int e = k % 7;
    return 32'((32'(e + 134) << 23) | 32'h007f0000);
  endfunction

  int sent = 0, recvd = 0, errors = 0;
  logic [31:0] exp_res [96];
  logic [15:0] exp_tag [96];

  // Present one column for exactly one cycle, then `gap` idle cycles. No handshake: the DUT takes the column
  // on the cycle col_valid is high (contract: at most 16 undrained columns, which this cadence respects).
  task automatic send_col(input int k, input int gap);
    col_valid <= 1'b1;
    col_tag   <= 16'(k);
    lanes     <= lanes_of(k);
    exp_res[k] = expect_of(k);
    exp_tag[k] = 16'(k);
    @(posedge clk);
    col_valid <= 1'b0;
    sent++;
    repeat (gap) @(posedge clk);
  endtask

  initial begin
    rst = 1'b1;
    repeat (5) @(posedge clk);
    rst <= 1'b0;
    @(posedge clk);
    // pass 1: 3 columns with wide gaps (pipeline warm-up, results overlap sends)
    for (int k = 0; k < 3; k++) send_col(k, 14);
    // pass 2: two bursts of 8 inside the 16-per-window contract (12-cycle window, drains at 5)
    for (int k = 3; k < 11; k++) send_col(k, 11);
    for (int k = 11; k < 19; k++) send_col(k, 11);
    // pass 3: mixed gaps, FIFO wraps past 16 slots
    for (int k = 19; k < 48; k++) send_col(k, (k % 4 == 3) ? 2 : 11);
    col_valid <= 1'b0;
    wait (recvd == 48);
    if (errors == 0 && !col_ovr) $display("RR16 PASS (48 columns, %0d results, 0 mismatches)", recvd);
    else $display("RR16 FAIL: %0d errors over %0d results, ovr=%b", errors, recvd, col_ovr);
    $finish;
  end

  // watchdog
  initial begin
    #400000;
    $display("RR16 FAIL: timeout, sent %0d recvd %0d errors %0d ovr=%b", sent, recvd, errors, col_ovr);
    $finish;
  end

  // pointer-level probe: drains (pushes) vs results (pops)
  logic [3:0] last_tw, last_rd;
  always @(posedge clk) begin
    if (!rst) begin
      if (dut.drain_start && sent < 60)
        $display("[DRN] t=%0t rdp=%0d tmem=%h twr=%0d", $time, dut.rd_ptr, dut.tmem[dut.rd_ptr], dut.twr_ptr);
      if (dut.res_valid && recvd < 8)
        $display("[POP] t=%0t trd=%0d tfifo=%h tag=%h twr=%0d tcnt=%0d",
                 $time, dut.trd_ptr, dut.tfifo[dut.trd_ptr], res_tag, dut.twr_ptr, dut.tcount);
    end
  end

  always @(posedge clk) begin
    if (!rst && res_valid) begin
      if (recvd < 4)
        $display("[RES ] i=%0d t=%0t res=%h tag=%h", recvd, $time, res, res_tag);
      if (res !== exp_res[recvd] || res_tag !== exp_tag[recvd] || special !== 1'b0 || col_ovr) begin
        errors++;
        $display("mismatch at result %0d: res %h exp %h tag %h exp %h special %b ovr %b",
                 recvd, res, exp_res[recvd], res_tag, exp_tag[recvd], special, col_ovr);
      end
      recvd++;
    end
  end

endmodule
