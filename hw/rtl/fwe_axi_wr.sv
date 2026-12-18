// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_axi_wr: result rows to DDR4 (docs/m1-hw-integration.md 3.2).
// Packs 8 fp32 rows per 256-bit beat (row 8b + i in bits 32i+31:32i), buffers the beats, and writes them at
// base + 32 * b with INCR bursts of 16 beats (512 bytes; a 4 KiB-aligned base keeps every burst inside 4 KiB).
// The last burst of a job may be shorter and its last beat may be partial (WSTRB covers the rows present).
// W data is sent only for bursts whose AW has been issued. `done` rises once the job's last row has been packed,
// every beat has been sent and every write response has returned.
module fwe_axi_wr #(
    parameter int WDEPTH = 32   // beat buffer, >= 16
) (
    input  logic         clk,
    input  logic         rst,
    input  logic         start,      // job start: latch base, clear state
    input  logic [31:0]  base,
    // results
    input  logic [31:0]  s_tdata,
    input  logic         s_tvalid,
    output logic         s_tready,
    input  logic         s_tlast,
    // AXI4 write channels
    output logic [31:0]  awaddr,
    output logic [7:0]   awlen,
    output logic         awvalid,
    input  logic         awready,
    output logic [255:0] wdata,
    output logic [31:0]  wstrb,
    output logic         wlast,
    output logic         wvalid,
    input  logic         wready,
    input  logic [1:0]   bresp,
    input  logic         bvalid,
    // status
    output logic         done,       // level: job fully written (until the next start)
    output logic         err_resp,   // pulse: BRESP != OKAY
    output logic         err_stray,  // pulse: a write response with no write outstanding (ignored)
    output logic [31:0]  rows
);

  localparam int AW = $clog2(WDEPTH);

  initial begin
    if (WDEPTH < 16 || (WDEPTH & (WDEPTH - 1)) != 0) $fatal(1, "fwe_axi_wr: WDEPTH must be a power of two >= 16");
  end

  // ---------------- packing ----------------
  logic [255:0] pk_data;
  logic [2:0]   pk_n;
  logic         last_pushed;

  logic [255:0] fb_data [WDEPTH];
  logic [31:0]  fb_strb [WDEPTH];
  logic [AW:0]  fb_wp, fb_rp;
  wire  [AW:0]  fb_count = fb_wp - fb_rp;

  assign s_tready = (fb_count != (AW+1)'(WDEPTH)) && !last_pushed;
  wire take = s_tvalid && s_tready;
  wire beat_full = take && ((pk_n == 3'd7) || s_tlast);

  logic [255:0] pk_next;
  always_comb begin
    pk_next = pk_data;
    pk_next[32*pk_n +: 32] = s_tdata;
  end

  // ---------------- burst issue ----------------
  logic [31:0] base_q;
  logic [31:0] pushed, aw_beats, w_sent;   // beats
  logic [3:0]  w_in_burst;
  logic [15:0] b_out;                      // AWs accepted whose B has not returned
  wire  [31:0] unissued = pushed - aw_beats;
  wire         aw_all = last_pushed && (unissued == 0);
  wire         aw_issue = !awvalid && ((unissued >= 32'd16) || (last_pushed && unissued != 0));
  wire  [7:0]  aw_n = (unissued >= 32'd16) ? 8'd16 : unissued[7:0];

  assign wvalid = (w_sent != aw_beats);
  assign wdata  = fb_data[fb_rp[AW-1:0]];
  assign wstrb  = fb_strb[fb_rp[AW-1:0]];
  assign wlast  = (w_in_burst == 4'd15) || (aw_all && (w_sent + 32'd1 == aw_beats));
  wire w_fire = wvalid && wready;
  wire aw_fire = awvalid && awready;

  always_ff @(posedge clk) begin
    if (take) begin
      if (beat_full) begin
        fb_data[fb_wp[AW-1:0]] <= pk_next;
        fb_strb[fb_wp[AW-1:0]] <= (pk_n == 3'd7) ? 32'hffff_ffff : ((32'd1 << (4 * (pk_n + 3'd1))) - 32'd1);
      end
      pk_data <= pk_next;
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      pk_n <= '0;
      last_pushed <= 1'b1;   // no result is taken before the first start
      fb_wp <= '0;
      fb_rp <= '0;
      pushed <= '0;
      aw_beats <= '0;
      w_sent <= '0;
      w_in_burst <= '0;
      b_out <= '0;
      awvalid <= 1'b0;
      done <= 1'b0;
      err_resp <= 1'b0;
      err_stray <= 1'b0;
      rows <= '0;
    end else begin
      err_resp <= bvalid && (b_out != 0) && (bresp != 2'b00);
      err_stray <= bvalid && (b_out == 0);
      if (start) begin
        base_q <= base;
        pk_n <= '0;
        last_pushed <= 1'b0;
        pushed <= '0;
        aw_beats <= '0;
        w_sent <= '0;
        w_in_burst <= '0;
        done <= 1'b0;
        rows <= '0;
        // fb pointers are equal and b_out is zero between jobs (the previous job ended with done)
      end else begin
        if (take) begin
          rows <= rows + 1;
          pk_n <= beat_full ? 3'd0 : pk_n + 3'd1;
          if (beat_full) begin
            fb_wp <= fb_wp + 1'b1;
            pushed <= pushed + 1;
          end
          if (s_tlast) last_pushed <= 1'b1;
        end
        if (aw_fire) awvalid <= 1'b0;
        if (aw_issue) begin
          awvalid  <= 1'b1;
          awaddr   <= base_q + {aw_beats[26:0], 5'd0};
          awlen    <= aw_n - 8'd1;
          aw_beats <= aw_beats + 32'(aw_n);
        end
        if (w_fire) begin
          fb_rp <= fb_rp + 1'b1;
          w_sent <= w_sent + 1;
          w_in_burst <= wlast ? 4'd0 : w_in_burst + 4'd1;
        end
        done <= aw_all && !awvalid && (w_sent == aw_beats) && (b_out == 0) && !aw_issue && !w_fire;
      end
      // A B with nothing outstanding (left over from a reset) must not wrap the count and hang the next job.
      // Counted from the AW handshake: a B while the first AW still waits for AWREADY is stray, and must not
      // stand in for the real response.
      b_out <= b_out + (aw_fire ? 16'd1 : 16'd0) - ((bvalid && b_out != 0) ? 16'd1 : 16'd0);
    end
  end

endmodule
