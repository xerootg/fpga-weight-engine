// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_dot_top: IQ4_XS x Q8_K matrix-multi-column pipeline (milestone 1 step 3, milestone 2 K-column mode).
// See docs/m1-rtl-architecture.md and docs/m2-kcolumn.md.
//
// Weight stream (s_axis_w): 256-bit beats of IQ4_XS blocks, R rows interleaved per super-block:
//   for g in groups: for j in 0..nb-1: for r in 0..R-1: block(row R*g + r, super-block j)
// Activations: cfg_k Q8_K columns, column c in act_buf instance c, one half selected by cfg_act_sel.
// Results (m_axis_res): one fp32 per (row, column) in row-major order (row 0 columns 0..k-1, row 1 columns
// 0..k-1, ...), tlast on the job's last float. Every (row, column) result is bit-exact with ggml's x86 AVX2
// ggml_vec_dot_iq4_xs_q8_K for that column.
//
// Pipeline timing from a realigned word at cycle t0 (all fixed latency, valid-gated, no stalls after realign):
//   t0+2       decode out, activation read data
//   t0+2+LAT   D = d * d8 (scale fp32_fma, issued with the cidx 3 word)
//   t0+4       quads (dot64), t0+7 lane sums (lane_accum), t0+10 lane sums as fp32 (3-stage conversion),
//              delayed to t0+2+LAT
//   then lane_fma (issue 4 cycles, LAT), row_reduce (3 levels), row skid buffer, result FIFO.
// All cfg_k columns share the weight path (realign, decode, tags) and therefore produce each row's k floats in
// the same cycle; the row packer drains them into the result FIFO at one fp32 per cycle through a two-row skid
// buffer (a row arrives every 4 cycles, at most K_MAX floats are drained per row).
//
// Columns above cfg_k still run (their activation data is stale) but their results are discarded and their
// data-dependent error flags (NaN/Inf) are ignored; their timing invariants are still checked.
//
// Job start: `start` latches the configuration; the word and beat counts are computed over three cycles
// (`busy` is high from the cycle after `start`), then the input opens.
module fwe_dot_top #(
    parameter int R       = 4,
    parameter int LAT     = 13,
    parameter int FDEPTH  = 512,
    parameter int K_MAX   = 4,
    parameter int KW      = $clog2(K_MAX + 1)   // holds 0..K_MAX
) (
    input  logic         clk,
    input  logic         rst,
    // weight stream
    input  logic [255:0] s_axis_w_tdata,
    input  logic         s_axis_w_tvalid,
    output logic         s_axis_w_tready,
    input  logic         s_axis_w_tlast,
    // activation buffer write ports (column selected by the copy state machine)
    input  logic         act_wr_en,
    input  logic [KW-1:0] act_wr_col,
    input  logic         act_wr_buf,
    input  logic [8:0]   act_wr_addr,
    input  logic [511:0] act_wr_data,
    input  logic         act_wd_en,
    input  logic [KW-1:0] act_wd_col,
    input  logic         act_wd_buf,
    input  logic [6:0]   act_wd_addr,
    input  logic [31:0]  act_wd_data,
    // results
    output logic [31:0]  m_axis_res_tdata,
    output logic         m_axis_res_tvalid,
    input  logic         m_axis_res_tready,
    output logic         m_axis_res_tlast,
    // job control
    input  logic [KW-1:0] cfg_k,        // columns per job, 1..K_MAX (0 or above K_MAX raises err_align)
    input  logic [7:0]   cfg_nb,       // super-blocks per row, 1..128 (0 or above 128 raises err_align)
    input  logic [15:0]  cfg_groups,   // row groups of R rows
    input  logic         cfg_act_sel,  // act_buf half to read
    input  logic         start,
    output logic         busy,
    output logic         done,
    output logic         err_special,  // sticky: NaN/Inf seen in an active column
    output logic         err_align,    // sticky: tlast mismatch, block count not a multiple of 4, bad cfg_nb/cfg_k
    output logic         err_internal  // sticky: pipeline invariant violated (should never happen)
);
  import fwe_pkg::*;

  localparam int SW = (R > 1) ? $clog2(R) : 1;
  // Credit counter width: reserved never exceeds FDEPTH and the compare adds K*R; sized so neither the counter
  // nor the compare can wrap at any FDEPTH.
  localparam int CW = $clog2(FDEPTH + 2 * R * K_MAX + 1);
  localparam int TW = SW + 2;              // {slot, first_sb, last_sb}
  localparam int TW2 = TW + 7 + 7 + 2;     // lane_accum tag width
  localparam int DLY = LAT - 8;            // int->fp32 conversion delay to meet D
  localparam int SKB = 2;                  // rows in flight between row_reduce and the result FIFO
  localparam int SKAW = $clog2(SKB);
  localparam int DW = (K_MAX > 1) ? $clog2(K_MAX) : 1;  // row-packer float index: holds 0..K_MAX-1

  // ---------------- job registers and counters ----------------
  logic [KW-1:0] k_q;
  logic [7:0]   nb_q;
  logic [15:0]  groups_q;
  logic         sel_q;
  logic [31:0]  words_left, beats_left, floats_last, rows_pushed;
  logic [31:0]  rows_total, rows_skid;
  logic [1:0]   c_cnt;
  logic [SW-1:0] slot_cnt;
  logic [7:0]   j_cnt;
  logic [CW-1:0] reserved; // result FIFO entries reserved and not yet popped
  logic         credit_ok;  // reserved + K*R <= FDEPTH, registered
  logic         run;        // counters loaded, stream open
  logic [2:0]   setup;      // job start pipeline: setup[i] is high i+1 cycles after start
  logic [23:0]  gn_q;       // groups * nb
  logic [31:0]  blocks_q;   // groups * R * nb
  logic         words_nz, beats_nz;

  wire job_start = start && !busy;
  assign busy = run || (|setup);

  // active-column mask: act_mask[c] = (c < k_q)
  wire [K_MAX-1:0] act_mask = (32'd1 << k_q) - 32'd1;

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

  // result FIFO push (driven by the row packer below); the per-column valids and the row-packer push event
  // are declared early because the job control counts rows pushed
  logic [K_MAX-1:0] res_valid_c;
  logic             res_valid;
  wire              skb_push = res_valid;
  logic             fifo_push;
  logic [31:0]      fifo_data;
  logic             fifo_last;
  assign res_valid = res_valid_c[0];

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
      k_q <= KW'(1);  // defined reset value: the credit math reads k_q every cycle, also before any job
    end else begin
      done <= 1'b0;
      setup <= {setup[1:0], job_start};
      if (job_start) begin
        k_q         <= cfg_k;
        nb_q        <= cfg_nb;
        groups_q    <= cfg_groups;
        sel_q       <= cfg_act_sel;
        rows_pushed <= '0;
        rows_skid   <= '0;
        c_cnt       <= '0;
        slot_cnt    <= '0;
        j_cnt       <= '0;
      end
      if (setup[0]) begin
        gn_q <= 24'(groups_q) * 24'(nb_q);
      end
      if (setup[1]) begin
        blocks_q    <= 32'(gn_q) * R;
        rows_total  <= 32'(groups_q) * R;
        floats_last <= 32'(groups_q) * R * 32'(k_q) - 1;
      end
      if (setup[2]) begin
        words_left <= blocks_q * 4;
        beats_left <= (blocks_q << 2) + (blocks_q >> 2);  // blocks * 17 / 4, exact for a multiple of 4
        words_nz   <= (blocks_q != 0);
        beats_nz   <= (blocks_q != 0);
        run        <= (blocks_q != 0) && (nb_q <= 8'd128);
        err_align  <= (blocks_q[1:0] != 2'd0) || (nb_q > 8'd128) || (blocks_q == 0)
                      || (k_q == '0) || (k_q > KW'(K_MAX));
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
        if (fifo_push) rows_pushed <= rows_pushed + 1;
        if (skb_push) rows_skid <= rows_skid + 1;
        if (run && fifo_push && rows_pushed == floats_last) begin
          run  <= 1'b0;
          done <= 1'b1;
        end
      end
      begin
        logic [CW-1:0] rn;
        rn = reserved + ((ra_fire && grp_start) ? CW'(k_q) * CW'(R) : CW'(0)) - (pop ? CW'(1) : CW'(0));
        reserved  <= rn;
        credit_ok <= (rn + CW'(k_q) * CW'(R)) <= CW'(FDEPTH);
      end
    end
  end

  // ---------------- activation buffers (one per column) ----------------
  logic [511:0] act_qs [K_MAX];
  logic [31:0]  act_d  [K_MAX];

  for (genvar c = 0; c < K_MAX; c++) begin : g_act
    act_buf u_act (
      .clk(clk),
      .wr_en(act_wr_en && (act_wr_col == KW'(c))), .wr_buf(act_wr_buf), .wr_addr(act_wr_addr),
      .wr_data(act_wr_data),
      .wd_en(act_wd_en && (act_wd_col == KW'(c))), .wd_buf(act_wd_buf), .wd_addr(act_wd_addr),
      .wd_data(act_wd_data),
      .rd_buf(sel_q), .rd_addr({j_cnt[6:0], ra_cidx}), .rd_daddr(j_cnt[6:0]),
      .rd_qs(act_qs[c]), .rd_d(act_d[c]));
  end

  // ---------------- decode (shared weight path) ----------------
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

  // ---------------- per-column pipelines ----------------
  // Each column is an independent copy of the M1 pipeline from the activation read onward; all columns share
  // the weight path and the tags, so every valid fires on the same cycle in every column.
  logic [K_MAX-1:0]             d_valid_c, d_special_c;
  logic [K_MAX-1:0][31:0]       d_val;
  logic [K_MAX-1:0]             blk_valid_c;
  logic [K_MAX-1:0]             lf_special_c, lf_overlap_c, rr_special_c;
  logic [K_MAX-1:0][31:0]       res_c;

  for (genvar c = 0; c < K_MAX; c++) begin : g_col
    // D = d * d8 (exact fp32 multiply as fma(d, d8, -0))
    logic        sc_valid, sc_special;
    logic [31:0] sc_val;

    fp32_fma #(.LAT(LAT)) u_scale (
      .clk(clk), .rst(rst), .in_valid(dec_valid && dec_cidx == 2'd3), .a(dec_d32), .b(act_d[c]),
      .c(32'h80000000), .out_valid(sc_valid), .y(sc_val), .special(sc_special));

    logic dot_valid;
    logic [15:0][17:0] dot_quad;
    logic [TW2-1:0]    dot_tag;

    dot64 #(.TW(TW2)) u_dot (
      .clk(clk), .rst(rst), .in_valid(dec_valid), .w(dec_w), .a(act_qs[c]),
      .in_tag({dec_tag, dec_ls0, dec_ls1, dec_cidx}),
      .out_valid(dot_valid), .quad(dot_quad), .out_tag(dot_tag));

    logic           la_valid;
    logic [7:0][24:0] la_L;
    logic [TW-1:0]  la_tag;

    lane_accum #(.TW(TW)) u_la (
      .clk(clk), .rst(rst), .in_valid(dot_valid), .quad(dot_quad),
      .ls0(dot_tag[15:9]), .ls1(dot_tag[8:2]), .cidx(dot_tag[1:0]), .in_tag(dot_tag[TW2-1:16]),
      .blk_valid(la_valid), .L(la_L), .out_tag(la_tag));

    // int25 -> fp32 (exact) in three stages (magnitude, leading-one position, shift and pack), then a delay
    // to meet D.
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

    wire             col_blk_valid = lf_valid[DLY];
    wire [7:0][31:0] col_blk_Lf    = lf_val[DLY];
    wire [TW-1:0]    col_blk_tag   = lf_tag[DLY];

    logic        pair_valid, lf_special, lf_overlap;
    logic [1:0]  pair_idx;
    logic [31:0] pair_lo, pair_hi;

    lane_fma #(.R(R), .LAT(LAT)) u_lfma (
      .clk(clk), .rst(rst), .blk_valid(col_blk_valid), .Lf(col_blk_Lf), .D(sc_val),
      .slot(col_blk_tag[TW-1:2]), .first_sb(col_blk_tag[1]), .last_sb(col_blk_tag[0]),
      .pair_valid(pair_valid), .pair_idx(pair_idx), .pair_lo(pair_lo), .pair_hi(pair_hi),
      .special(lf_special), .err_overlap(lf_overlap));

    logic        col_res_valid, rr_special;
    logic [31:0] col_res;

    row_reduce #(.LAT(LAT)) u_rr (
      .clk(clk), .rst(rst), .pair_valid(pair_valid), .pair_idx(pair_idx), .pair_lo(pair_lo), .pair_hi(pair_hi),
      .res_valid(col_res_valid), .res(col_res), .special(rr_special));

    assign d_valid_c[c]    = sc_valid;
    assign d_val[c]        = sc_val;
    assign d_special_c[c]  = sc_special;
    assign blk_valid_c[c]  = col_blk_valid;
    assign lf_special_c[c] = lf_special;
    assign lf_overlap_c[c] = lf_overlap;
    assign rr_special_c[c] = rr_special;
    assign res_valid_c[c]  = col_res_valid;
    assign res_c[c]        = col_res;
  end

  // ---------------- row packer: k floats per row, one fp32 per cycle into the result FIFO ----------------
  logic [K_MAX-1:0][31:0] skb [SKB];
  logic         skb_last [SKB];
  logic [SKAW:0] skb_wp, skb_rp;             // wrap by overflow
  logic [DW-1:0] dr_idx;                     // float index within the row being drained
  logic         skb_overflow;

  localparam logic [SKAW:0] SKB_E = SKB'(SKB);

  wire skb_full = (skb_wp != skb_rp) && ((skb_wp - skb_rp) == SKB_E);

  wire dr_en   = (skb_wp != skb_rp);
  wire row_end = (dr_idx == (k_q - 1'b1));   // last float of the row being drained
  assign fifo_push = dr_en;
  assign fifo_data = skb[skb_rp[SKAW-1:0]][dr_idx];
  assign fifo_last = row_end && skb_last[skb_rp[SKAW-1:0]];   // tlast only on the job's final float

  always_ff @(posedge clk) begin
    if (rst) begin
      skb_wp <= '0;
      skb_rp <= '0;
      dr_idx <= '0;
      skb_overflow <= 1'b0;
    end else begin
      if (job_start) dr_idx <= '0;
      if (skb_push) begin
        if (skb_full) skb_overflow <= 1'b1;
        skb[skb_wp[SKAW-1:0]]       <= res_c;
        skb_last[skb_wp[SKAW-1:0]]  <= (rows_skid == rows_total - 1);
        skb_wp <= skb_wp + 1'b1;
      end
      if (fifo_push) begin
        dr_idx <= row_end ? '0 : dr_idx + 1'b1;
        if (row_end) skb_rp <= skb_rp + 1'b1;
      end
    end
  end

  logic fifo_overflow;
  result_fifo #(.DEPTH(FDEPTH)) u_fifo (
    .clk(clk), .rst(rst), .push(fifo_push), .push_data(fifo_data), .push_last(fifo_last),
    .m_tdata(m_axis_res_tdata), .m_tvalid(m_axis_res_tvalid), .m_tready(m_axis_res_tready),
    .m_tlast(m_axis_res_tlast), .overflow(fifo_overflow));

  // ---------------- sticky error flags ----------------
  wire d_special_any  = |(d_special_c & act_mask);
  wire lf_special_any = |(lf_special_c & act_mask);
  wire rr_special_any = |(rr_special_c & act_mask);

  always_ff @(posedge clk) begin
    if (rst || job_start) begin
      err_special  <= 1'b0;
      err_internal <= 1'b0;
    end else begin
      if (d_special_any || lf_special_any || rr_special_any) err_special <= 1'b1;
      if (lf_overlap_c[0] || fifo_overflow || skb_overflow
          || (blk_valid_c != {K_MAX{d_valid_c[0]}})
          || (res_valid_c != {K_MAX{res_valid_c[0]}})) err_internal <= 1'b1;
    end
  end

  initial begin
    if (LAT < 8) $fatal(1, "fwe_dot_top: LAT must be >= 8");
    if (FDEPTH < R * K_MAX) $fatal(1, "fwe_dot_top: FDEPTH must be >= R*K_MAX");
    if (K_MAX < 1 || (K_MAX & (K_MAX - 1)) != 0) $fatal(1, "fwe_dot_top: K_MAX must be a power of two");
  end

endmodule
