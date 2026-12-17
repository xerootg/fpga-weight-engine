// SPDX-License-Identifier: GPL-3.0-only
//
// Full bench for fwe_dot_top against ggml reference vectors (host/refgen).
// For each job in <VEC>/jobs.txt: load the activation columns into one act_buf half (alternating), start,
// stream weight beats with random valid gaps, drain results with random tready, compare every (row, column)
// result bit for bit against ggml's dispatched (x86 AVX2) kernel; also report the difference to the generic C
// kernel. The 'ovf*' jobs are skipped here: they are ERR_SPECIAL flag tests run by tb_fwe_axi.
// Plusargs: +VEC=<dir>  +SEED=<n>  +GAP=<percent idle input cycles>  +STALL=<percent tready low>
`timescale 1ns / 1ps
module tb_fwe_dot #(
    parameter int FDEPTH = 512  // result FIFO depth; small values exercise the credit backpressure
);
  localparam int R = 4;
  localparam int LAT = 13;

  logic clk = 0, rst = 1;
  always #1 clk = ~clk;

  logic [255:0] s_axis_w_tdata;
  logic         s_axis_w_tvalid = 0, s_axis_w_tready, s_axis_w_tlast = 0;
  logic         act_wr_en = 0, act_wr_buf = 0, act_wd_en = 0, act_wd_buf = 0;
  logic [8:0]   act_wr_addr;
  logic [511:0] act_wr_data;
  logic [6:0]   act_wd_addr;
  logic [31:0]  act_wd_data;
  logic [31:0]  m_axis_res_tdata;
  logic         m_axis_res_tvalid, m_axis_res_tready = 0, m_axis_res_tlast;
  logic [7:0]   cfg_nb;
  logic [15:0]  cfg_groups;
  logic         cfg_act_sel = 0, start = 0;
  logic [2:0]   cfg_k = 1;         // single-column: the dot bench pins the M1 shape (docs/m2-kcolumn.md)
  logic [2:0]   act_wr_col = '0, act_wd_col = '0;
  logic         busy, done, err_special, err_align, err_internal;

  fwe_dot_top #(.R(R), .LAT(LAT), .FDEPTH(FDEPTH)) dut (.*);

  string vec;
  int    gap_pct = 30, stall_pct = 30;
  int    seed = 1;
  int    max_jobs = 1000;
  int    total_rows = 0, total_real_rows = 0, total_floats = 0, total_bad = 0, total_jobs = 0,
         flag_errors = 0, extra_rows = 0;
  real   max_abs_err_cpu = 0.0, max_abs_err_gen = 0.0, max_rel_err_gen = 0.0;
  longint cycles_total = 0, beats_total = 0;

  function automatic real f32(input logic [31:0] u);
    return $bitstoshortreal(u);
  endfunction

  function automatic real fabs(input real x);
    return x < 0 ? -x : x;
  endfunction

  task automatic load_acts(input string name, input int nb, input int cols, input bit sel);
    int fd, r;
    logic [511:0] q;
    logic [31:0] d;
    fd = $fopen({vec, "/", name, ".aq.hex"}, "r");
    if (fd == 0) $fatal(1, "missing %s.aq.hex", name);
    for (int c = 0; c < cols; c++) begin
      for (int i = 0; i < 4 * nb; i++) begin
        r = $fscanf(fd, "%h\n", q);
        @(negedge clk);
        act_wr_en = 1; act_wr_buf = sel; act_wr_col = c[2:0]; act_wr_addr = i[8:0]; act_wr_data = q;
      end
    end
    $fclose(fd);
    @(negedge clk);
    act_wr_en = 0;
    fd = $fopen({vec, "/", name, ".ad.hex"}, "r");
    for (int c = 0; c < cols; c++) begin
      for (int j = 0; j < nb; j++) begin
        r = $fscanf(fd, "%h\n", d);
        @(negedge clk);
        act_wd_en = 1; act_wd_buf = sel; act_wd_col = c[2:0]; act_wd_addr = j[6:0]; act_wd_data = d;
      end
    end
    $fclose(fd);
    @(negedge clk);
    act_wd_en = 0;
  endtask

  task automatic drive_weights(input string name, input int beats);
    int fd, r;
    logic [255:0] w;
    fd = $fopen({vec, "/", name, ".w.hex"}, "r");
    if (fd == 0) $fatal(1, "missing %s.w.hex", name);
    for (int i = 0; i < beats; i++) begin
      r = $fscanf(fd, "%h\n", w);
      @(negedge clk);
      while ($urandom_range(99) < gap_pct) begin
        s_axis_w_tvalid = 0;
        s_axis_w_tdata = 'x;
        @(negedge clk);
      end
      s_axis_w_tvalid = 1; s_axis_w_tdata = w; s_axis_w_tlast = (i == beats - 1);
      #0.1;
      while (!s_axis_w_tready) begin  // tready is stable between negedge and posedge
        @(negedge clk);
        #0.1;
      end
    end
    @(negedge clk);
    s_axis_w_tvalid = 0; s_axis_w_tlast = 0;
    $fclose(fd);
  endtask

  task automatic check_results(input string name, input int rows_padded, input int rows_real,
                               input int cols);
    int fd, r, bad;
    logic [31:0] e_cpu, e_gen;
    bad = 0;
    fd = $fopen({vec, "/", name, ".exp.hex"}, "r");
    if (fd == 0) $fatal(1, "missing %s.exp.hex", name);
    for (int i = 0; i < rows_padded * cols; i++) begin
      r = $fscanf(fd, "%h %h\n", e_cpu, e_gen);
      // random backpressure; outputs are sampled between negedge and posedge, where they are stable
      forever begin
        @(negedge clk);
        m_axis_res_tready = ($urandom_range(99) >= stall_pct);
        #0.1;
        if (m_axis_res_tvalid && m_axis_res_tready) break;
      end
      if (m_axis_res_tlast !== (i == rows_padded * cols - 1)) begin
        $display("  %s row %0d col %0d: tlast=%0d wrong", name, i / cols, i % cols, m_axis_res_tlast);
        bad++;
      end
      if (m_axis_res_tdata !== e_cpu) begin
        bad++;
        if (bad <= 10)
          $display("  %s row %0d col %0d: got %08x (%g) expected %08x (%g)%s", name, i / cols, i % cols,
                   m_axis_res_tdata, f32(m_axis_res_tdata), e_cpu, f32(e_cpu),
                   i / cols >= rows_real ? " [padding row]" : "");
        if (fabs(f32(m_axis_res_tdata) - f32(e_cpu)) > max_abs_err_cpu)
          max_abs_err_cpu = fabs(f32(m_axis_res_tdata) - f32(e_cpu));
      end
      if (fabs(f32(m_axis_res_tdata) - f32(e_gen)) > max_abs_err_gen)
        max_abs_err_gen = fabs(f32(m_axis_res_tdata) - f32(e_gen));
      if (f32(e_gen) != 0.0 && fabs((f32(m_axis_res_tdata) - f32(e_gen)) / f32(e_gen)) > max_rel_err_gen)
        max_rel_err_gen = fabs((f32(m_axis_res_tdata) - f32(e_gen)) / f32(e_gen));
    end
    @(negedge clk);
    m_axis_res_tready = 0;
    $fclose(fd);
    total_bad += bad;
    total_rows += rows_padded;
    total_real_rows += rows_real;
    total_floats += rows_padded * cols;
    $display("  %s: rows=%0d cols=%0d results=%0d mismatches=%0d", name, rows_padded, cols,
             rows_padded * cols, bad);
  endtask

  initial begin
    int fj, r, nb, groups, rows, beats;
    string name;
    longint t0;
    if (!$value$plusargs("VEC=%s", vec)) vec = "vectors";
    void'($value$plusargs("GAP=%d", gap_pct));
    void'($value$plusargs("STALL=%d", stall_pct));
    if ($value$plusargs("SEED=%d", seed)) process::self().srandom(seed);
    $display("tb_fwe_dot: vectors=%s gap=%0d%% stall=%0d%% seed=%0d R=%0d LAT=%0d FDEPTH=%0d", vec, gap_pct,
             stall_pct, seed, R, LAT, FDEPTH);

    repeat (5) @(posedge clk);
    @(negedge clk);
    rst = 0;

    fj = $fopen({vec, "/jobs.txt"}, "r");
    if (fj == 0) $fatal(1, "missing jobs.txt");
    void'($value$plusargs("MAXJOBS=%d", max_jobs));
    while (!$feof(fj) && total_jobs < max_jobs) begin
      int cols;
      r = $fscanf(fj, "%s %d %d %d %d %d\n", name, nb, groups, rows, beats, cols);
      if (r != 6) break;
      if (name.substr(0, 2) == "ovf") continue;  // ERR_SPECIAL flag tests (tb_fwe_axi), not data tests
      load_acts(name, nb, cols, total_jobs[0]);
      @(negedge clk);
      cfg_nb = nb[7:0]; cfg_groups = groups[15:0]; cfg_k = 3'(cols); cfg_act_sel = total_jobs[0]; start = 1;
      @(negedge clk);
      start = 0;
      t0 = $time;
      $display("[%0t] tb: job %s started (nb=%0d groups=%0d beats=%0d cols=%0d)", $time, name, nb, groups,
               beats, cols);
      fork
        drive_weights(name, beats);
        check_results(name, groups * R, rows, cols);
      join
      $display("[%0t] tb: job %s fork done", $time, name);
      cycles_total += ($time - t0) / 2;
      beats_total += beats;
      // No result may follow the job's last row: hold tready high well past the pipeline latency.
      begin
        int extra;
        extra = 0;
        @(negedge clk);
        m_axis_res_tready = 1;
        repeat (400) begin
          #0.1;
          if (m_axis_res_tvalid) begin
            extra++;
            if (extra <= 3) $display("  %s: extra result %08x after the last row", name, m_axis_res_tdata);
          end
          @(negedge clk);
        end
        m_axis_res_tready = 0;
        if (extra != 0) begin
          $display("  %s: %0d extra result(s)", name, extra);
          extra_rows += extra;
          flag_errors++;
        end
      end
      repeat (3) @(posedge clk);
      if (busy || err_special || err_align || err_internal) begin
        $display("  %s: flags busy=%0d err_special=%0d err_align=%0d err_internal=%0d", name, busy,
                 err_special, err_align, err_internal);
        flag_errors++;
      end
      total_jobs++;
    end
    $fclose(fj);

    $display("SUMMARY jobs=%0d rows=%0d (real %0d, padding %0d) results=%0d mismatches=%0d extra_rows=%0d flag_errors=%0d",
             total_jobs, total_rows, total_real_rows, total_rows - total_real_rows, total_floats, total_bad,
             extra_rows, flag_errors);
    $display("SUMMARY max_abs_err_vs_cpu=%g max_abs_diff_vs_generic=%g max_rel_diff_vs_generic=%g",
             max_abs_err_cpu, max_abs_err_gen, max_rel_err_gen);
    $display("SUMMARY beats=%0d cycles=%0d (input duty %0d%%)", beats_total, cycles_total,
             (100 * beats_total) / (cycles_total > 0 ? cycles_total : 1));
    if (total_bad == 0 && flag_errors == 0 && total_jobs > 0) $display("PASS (bit-exact vs ggml AVX2 kernel)");
    else $display("FAIL");
    $finish;
  end

  // Optional trace of internal events: +TRACE=<n> prints the first n block / row events plus job milestones.
  int trace_n = 0, trace_cnt = 0;
  bit seen_run = 0, seen_ra = 0, seen_push = 0, seen_done = 0;
  initial void'($value$plusargs("TRACE=%d", trace_n));
  always @(posedge clk) begin
    if (trace_n > 0) begin
      if (!seen_run && dut.run) begin
        $display("[%0t] run risen", $time);
        seen_run = 1;
      end
      if (!seen_ra && dut.ra_fire) begin
        $display("[%0t] first ra_fire (words_left=%0d)", $time, dut.words_left);
        seen_ra = 1;
      end
      if (!seen_push && dut.fifo_push) begin
        $display("[%0t] first fifo_push (rows_pushed=%0d floats_last=%0d)", $time, dut.rows_pushed,
                 dut.floats_last);
        seen_push = 1;
      end
      if (!seen_done && dut.done) begin
        $display("[%0t] done (rows_pushed=%0d)", $time, dut.rows_pushed);
        seen_done = 1;
      end
    end
    if (trace_cnt < trace_n) begin
      if (dut.g_col[0].col_blk_valid) begin
        $display("[%0t] blk slot=%0d first=%0d last=%0d D=%08x(dv=%0d) L=%h", $time,
                 dut.g_col[0].col_blk_tag[3:2], dut.g_col[0].col_blk_tag[1], dut.g_col[0].col_blk_tag[0],
                 dut.d_val[0], dut.d_valid_c[0], dut.g_col[0].col_blk_Lf);
        trace_cnt++;
      end
      if (dut.g_col[0].pair_valid) begin
        $display("[%0t] pair idx=%0d lo=%08x hi=%08x", $time, dut.g_col[0].pair_idx, dut.g_col[0].pair_lo,
                 dut.g_col[0].pair_hi);
      end
      if (dut.res_valid) begin
        $display("[%0t] res %08x", $time, dut.res_c[0]);
        trace_cnt++;
      end
    end
  end

  initial begin
    #4_000_000;
    $display("FAIL: timeout");
    $finish;
  end
endmodule
