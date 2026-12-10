// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_dot_top: IQ4_XS x Q8_K matrix-vector pipeline (milestone 1, step 3). See docs/m1-rtl-architecture.md.
//
// Weight stream (s_axis_w): 256-bit beats of IQ4_XS blocks, R rows interleaved per super-block:
//   for g in groups: for j in 0..nb-1: for r in 0..R-1: block(row R*g + r, super-block j)
// Activations: Q8_K qs and fp32 scales written into one half of the ping-pong act_buf before start.
// Results (m_axis_res): one fp32 per row, rows in order, tlast on the job's last row. Bit-exact with ggml's
// x86 AVX2 ggml_vec_dot_iq4_xs_q8_K.
//
// Pipeline timing from a realigned word at cycle t0 (all fixed latency, valid-gated, no stalls after realign):
//   t0+2       decode out, activation read data
//   t0+2+LAT   D = d * d8 (scale fp32_fma, issued with the cidx 3 word)
//   t0+4       quads (dot64), t0+7 lane sums (lane_accum), t0+10 lane sums as fp32 (3-stage conversion),
//              delayed to t0+2+LAT
//   then lane_fma (issue 4 cycles, LAT), row_reduce (3 levels), result FIFO.
//
// Job start: `start` latches the configuration; the word and beat counts are computed over three cycles
// (`busy` is high from the cycle after `start`), then the input opens.
module fwe_dot_top #(
    parameter int R       = 4,
    parameter int LAT     = 13,
    parameter int FDEPTH  = 512
) (
    input  logic         clk,
    input  logic         rst,
    // weight stream
    input  logic [255:0] s_axis_w_tdata,
    input  logic         s_axis_w_tvalid,
    output logic         s_axis_w_tready,
    input  logic         s_axis_w_tlast,
    // activation buffer write port
    input  logic         act_wr_en,
    input  logic         act_wr_buf,
    input  logic [8:0]   act_wr_addr,
    input  logic [511:0] act_wr_data,
    input  logic         act_wd_en,
    input  logic         act_wd_buf,
    input  logic [6:0]   act_wd_addr,
    input  logic [31:0]  act_wd_data,
    // results
    output logic [31:0]  m_axis_res_tdata,
    output logic         m_axis_res_tvalid,
    input  logic         m_axis_res_tready,
    output logic         m_axis_res_tlast,
    // job control
    input  logic [7:0]   cfg_nb,       // super-blocks per row, 1..128 (0 or above 128 raises err_align)
    input  logic [15:0]  cfg_groups,   // row groups of R rows
    input  logic         cfg_act_sel,  // act_buf half to read
    input  logic         start,
    output logic         busy,
    output logic         done,
    output logic         err_special,  // sticky: NaN/Inf seen
    output logic         err_align,    // sticky: tlast mismatch, block count not a multiple of 4, cfg_nb 0 or > 128
    output logic         err_internal  // sticky: pipeline invariant violated (should never happen)
);
  import fwe_pkg::*;

  localparam int SW = (R > 1) ? $clog2(R) : 1;
  // Credit counter width: reserved never exceeds FDEPTH and the comparison adds R; sized for FDEPTH + 2R so neither
  // the counter nor the compare can wrap at any FDEPTH (an 11-bit counter truncated FDEPTH >= 2048 to zero).
  localparam int CW = $clog2(FDEPTH + 2 * R + 1);

  // ---------------- job registers and counters ----------------
  logic [7:0]   nb_q;
  logic [15:0]  groups_q;
  logic         sel_q;
  logic [31:0]  words_left, beats_left, rows_last, rows_pushed;
  logic [1:0]   c_cnt;
  logic [SW-1:0] slot_cnt;
  logic [7:0]   j_cnt;
  logic [CW-1:0] reserved; // result FIFO entries reserved and not yet popped
  logic         credit_ok;  // reserved + R <= FDEPTH, registered
  logic         run;        // counters loaded, stream open
  logic [2:0]   setup;      // job start pipeline: setup[i] is high i+1 cycles after start
  logic [23:0]  gn_q;       // groups * nb
  logic [31:0]  blocks_q;   // groups * R * nb
  logic         words_nz, beats_nz;

  wire job_start = start && !busy;
  assign busy = run || (|setup);

  // ---------------- realign ----------------
  logic [63:0]  ra_hdr;
  logic [255:0] ra_chunk;
  logic [1:0]   ra_cidx;
  logic         ra_valid, ra_ready;

  wire grp_start = (ra_cidx == 2'd0) && (slot_cnt == '0) && (j_cnt == 8'd0);
  assign ra_ready = run && words_nz && (!grp_start || credit_ok);
  wire ra_fire = ra_valid && ra_ready;

  iq4xs_realign u_realign (
    .clk(clk), .rst(rst), .clear(job_start), .in_en(run && beats_nz),
    .s_tdata(s_axis_w_tdata), .s_tvalid(s_axis_w_tvalid), .s_tready(s_axis_w_tready),
    .hdr(ra_hdr), .chunk(ra_chunk), .cidx(ra_cidx), .valid(ra_valid), .ready(ra_ready));

  wire beat_fire = s_axis_w_tvalid && s_axis_w_tready;
  wire pop = m_axis_res_tvalid && m_axis_res_tready;

  logic       res_valid;
  logic [31:0] res;

  always_ff @(posedge clk) begin
    if (rst) begin
      run <= 1'b0;
      setup <= '0;
      done <= 1'b0;
      err_align <= 1'b0;
      words_left <= '0;
      beats_left <= '0;
      words_nz <= 1'b0;
      beats_nz <= 1'b0;
      reserved <= '0;
      credit_ok <= 1'b1;
    end else begin
      done <= 1'b0;
      setup <= {setup[1:0], job_start};
      if (job_start) begin
        nb_q        <= cfg_nb;
        groups_q    <= cfg_groups;
        sel_q       <= cfg_act_sel;
        rows_pushed <= '0;
        c_cnt       <= '0;
        slot_cnt    <= '0;
        j_cnt       <= '0;
      end
      if (setup[0]) begin
        gn_q       <= 24'(groups_q) * 24'(nb_q);
        rows_last  <= 32'(groups_q) * R - 1;
      end
      if (setup[1]) blocks_q <= 32'(gn_q) * R;
      if (setup[2]) begin
        words_left <= blocks_q * 4;
        beats_left <= (blocks_q << 2) + (blocks_q >> 2);  // blocks * 17 / 4, exact for a multiple of 4
        words_nz   <= (blocks_q != 0);
        beats_nz   <= (blocks_q != 0);
        run        <= (blocks_q != 0) && (nb_q <= 8'd128);
        err_align  <= (blocks_q[1:0] != 2'd0) || (nb_q > 8'd128) || (blocks_q == 0);
      end else begin
        if (beat_fire) begin
          beats_left <= beats_left - 1;
          beats_nz   <= (beats_left != 1);
          if (s_axis_w_tlast != (beats_left == 1)) err_align <= 1'b1;
        end
        if (ra_fire) begin
          words_left <= words_left - 1;
          words_nz   <= (words_left != 1);
          c_cnt <= c_cnt + 2'd1;
          if (c_cnt == 2'd3) begin
            if (slot_cnt == SW'(R - 1)) begin
              slot_cnt <= '0;
              j_cnt <= (j_cnt == nb_q - 8'd1) ? 8'd0 : j_cnt + 8'd1;
            end else begin
              slot_cnt <= slot_cnt + 1'b1;
            end
          end
        end
        if (res_valid) rows_pushed <= rows_pushed + 1;
        if (run && res_valid && rows_pushed == rows_last) begin
          run  <= 1'b0;
          done <= 1'b1;
        end
      end
      begin
        logic [CW-1:0] rn;
        rn = reserved + ((ra_fire && grp_start) ? CW'(R) : CW'(0)) - (pop ? CW'(1) : CW'(0));
        reserved  <= rn;
        credit_ok <= (rn + CW'(R)) <= CW'(FDEPTH);
      end
    end
  end

  // ---------------- activation buffer ----------------
  logic [511:0] act_qs;
  logic [31:0]  act_d;

  act_buf u_act (
    .clk(clk),
    .wr_en(act_wr_en), .wr_buf(act_wr_buf), .wr_addr(act_wr_addr), .wr_data(act_wr_data),
    .wd_en(act_wd_en), .wd_buf(act_wd_buf), .wd_addr(act_wd_addr), .wd_data(act_wd_data),
    .rd_buf(sel_q), .rd_addr({j_cnt[6:0], ra_cidx}), .rd_daddr(j_cnt[6:0]),
    .rd_qs(act_qs), .rd_d(act_d));

  // ---------------- decode ----------------
  localparam int TW = SW + 2;  // {slot, first_sb, last_sb}
  wire [TW-1:0] tag0 = {slot_cnt, j_cnt == 8'd0, j_cnt == nb_q - 8'd1};

  logic             dec_valid;
  logic [63:0][7:0] dec_w;
  logic signed [6:0] dec_ls0, dec_ls1;
  logic [31:0]      dec_d32;
  logic [1:0]       dec_cidx;
  logic [TW-1:0]    dec_tag;

  iq4xs_decode #(.TW(TW)) u_dec (
    .clk(clk), .rst(rst), .in_valid(ra_fire), .hdr(ra_hdr), .chunk(ra_chunk), .cidx(ra_cidx), .in_tag(tag0),
    .out_valid(dec_valid), .w(dec_w), .ls0(dec_ls0), .ls1(dec_ls1), .d32(dec_d32), .out_cidx(dec_cidx),
    .out_tag(dec_tag));

  // ---------------- D = d * d8 (exact fp32 multiply as fma(d, d8, -0)) ----------------
  logic        d_valid, d_special;
  logic [31:0] d_val;
  fp32_fma #(.LAT(LAT)) u_scale (
    .clk(clk), .rst(rst), .in_valid(dec_valid && dec_cidx == 2'd3), .a(dec_d32), .b(act_d), .c(32'h80000000),
    .out_valid(d_valid), .y(d_val), .special(d_special));

  // ---------------- products and lane sums ----------------
  localparam int TW2 = TW + 7 + 7 + 2;
  logic             dot_valid;
  logic [15:0][17:0] dot_quad;
  logic [TW2-1:0]   dot_tag;

  dot64 #(.TW(TW2)) u_dot (
    .clk(clk), .rst(rst), .in_valid(dec_valid), .w(dec_w), .a(act_qs),
    .in_tag({dec_tag, dec_ls0, dec_ls1, dec_cidx}),
    .out_valid(dot_valid), .quad(dot_quad), .out_tag(dot_tag));

  logic            la_valid;
  logic [7:0][24:0] la_L;
  logic [TW-1:0]   la_tag;

  lane_accum #(.TW(TW)) u_la (
    .clk(clk), .rst(rst), .in_valid(dot_valid), .quad(dot_quad),
    .ls0(dot_tag[15:9]), .ls1(dot_tag[8:2]), .cidx(dot_tag[1:0]), .in_tag(dot_tag[TW2-1:16]),
    .blk_valid(la_valid), .L(la_L), .out_tag(la_tag));

  // int25 -> fp32 (exact) in three stages (magnitude, leading-one position, shift and pack), then a delay to
  // meet D.
  localparam int DLY = LAT - 8;
  logic             cv_v1, cv_v2;
  logic [TW-1:0]    cv_t1, cv_t2;
  logic [7:0]       cv_s1, cv_s2;
  logic [7:0][23:0] cv_m1, cv_m2;   // |L| < 2^24
  logic [7:0][4:0]  cv_p2;          // leading-one position
  logic [7:0]       cv_z2;
  logic             lf_valid [DLY+1];
  logic [7:0][31:0] lf_val   [DLY+1];
  logic [TW-1:0]    lf_tag   [DLY+1];

  always_ff @(posedge clk) begin
    cv_v1 <= rst ? 1'b0 : la_valid;
    cv_t1 <= la_tag;
    for (int k = 0; k < 8; k++) begin
      cv_s1[k] <= la_L[k][24];
      cv_m1[k] <= 24'(la_L[k][24] ? -$signed(la_L[k]) : $signed(la_L[k]));
    end
    cv_v2 <= rst ? 1'b0 : cv_v1;
    cv_t2 <= cv_t1;
    cv_s2 <= cv_s1;
    cv_m2 <= cv_m1;
    for (int k = 0; k < 8; k++) begin
      logic [4:0] p;
      p = 5'd0;
      for (int i = 0; i < 24; i++) if (cv_m1[k][i]) p = 5'(i);
      cv_p2[k] <= p;
      cv_z2[k] <= (cv_m1[k] == 24'd0);
    end
    lf_valid[0] <= rst ? 1'b0 : cv_v2;
    lf_tag[0]   <= cv_t2;
    for (int k = 0; k < 8; k++) begin
      logic [23:0] mn;
      mn = cv_m2[k] << (5'd23 - cv_p2[k]);  // leading one at bit 23, dropped by the pack
      lf_val[0][k] <= cv_z2[k] ? 32'd0 : {cv_s2[k], 8'(cv_p2[k]) + 8'd127, mn[22:0]};
    end
    for (int i = 1; i <= DLY; i++) begin
      lf_valid[i] <= rst ? 1'b0 : lf_valid[i-1];
      lf_val[i]   <= lf_val[i-1];
      lf_tag[i]   <= lf_tag[i-1];
    end
  end

  wire             blk_valid = lf_valid[DLY];
  wire [7:0][31:0] blk_Lf    = lf_val[DLY];
  wire [TW-1:0]    blk_tag   = lf_tag[DLY];

  // ---------------- float accumulation and reduction ----------------
  logic        pair_valid, lf_special, lf_overlap;
  logic [1:0]  pair_idx;
  logic [31:0] pair_lo, pair_hi;

  lane_fma #(.R(R), .LAT(LAT)) u_lfma (
    .clk(clk), .rst(rst), .blk_valid(blk_valid), .Lf(blk_Lf), .D(d_val),
    .slot(blk_tag[TW-1:2]), .first_sb(blk_tag[1]), .last_sb(blk_tag[0]),
    .pair_valid(pair_valid), .pair_idx(pair_idx), .pair_lo(pair_lo), .pair_hi(pair_hi),
    .special(lf_special), .err_overlap(lf_overlap));

  logic rr_special;
  row_reduce #(.LAT(LAT)) u_rr (
    .clk(clk), .rst(rst), .pair_valid(pair_valid), .pair_idx(pair_idx), .pair_lo(pair_lo), .pair_hi(pair_hi),
    .res_valid(res_valid), .res(res), .special(rr_special));

  logic fifo_overflow;
  result_fifo #(.DEPTH(FDEPTH)) u_fifo (
    .clk(clk), .rst(rst), .push(res_valid), .push_data(res), .push_last(rows_pushed == rows_last),
    .m_tdata(m_axis_res_tdata), .m_tvalid(m_axis_res_tvalid), .m_tready(m_axis_res_tready),
    .m_tlast(m_axis_res_tlast), .overflow(fifo_overflow));

  // ---------------- sticky error flags ----------------
  always_ff @(posedge clk) begin
    if (rst || job_start) begin
      err_special  <= 1'b0;
      err_internal <= 1'b0;
    end else begin
      if (d_special || lf_special || rr_special) err_special <= 1'b1;
      if (lf_overlap || fifo_overflow || (blk_valid != d_valid)) err_internal <= 1'b1;
    end
  end

  initial begin
    if (LAT < 8) $fatal(1, "fwe_dot_top: LAT must be >= 8");
    if (FDEPTH < R) $fatal(1, "fwe_dot_top: FDEPTH must be >= R");
  end

endmodule
