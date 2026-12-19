// SPDX-License-Identifier: GPL-3.0-only
//
// Bench for fwe_axi_top (docs/m1-hw-integration.md section 7): AXI-Lite register driver plus an AXI4 slave
// memory model holding the refgen jobs (host/refgen) in the DDR4 layout of section 3.
// The memory model has random read latency, random RVALID gaps, random ARREADY/AWREADY/WREADY stalls and delayed
// BVALID, and checks the burst rules: ARSIZE/AWSIZE = 32 bytes, INCR, no burst across 4 KiB, WLAST on the burst's
// last beat, WSTRB full except on a job's last beat, RREADY never low while RVALID is high, DONE only after the
// last write response.
// Sequence: ID/PARAMS/SCRATCH; every job with LOAD_ACT (halves alternate) and again without LOAD_ACT; two jobs
// resident in the two halves at once; bad configurations (ERR_CFG, no AXI traffic); CLEAR; START while busy;
// stray beats; RLAST errors; a dot-core error not leaking into the next job; NaN scales in column 0 and in
// column 1 of a K = 2 job (ERR_SPECIAL) with the stale column masked at K = 1; row-reduce overflow jobs
// ('ovf*', ERR_SPECIAL from finite partials); SLVERR on activation reads, weight reads and the last write
// response (ERR_AXI); results ending exactly at 2 GiB; K-scaled region bounds and overlaps; a resident job on a
// half whose load copy failed (ERR_AXI, poisoned half). Queue tests Q1 to Q15 (docs/m3-pipelined-engine.md).
// Every result row is compared bit for bit with ggml's AVX2 kernel output, and the bytes after the last row of a
// partial beat must stay untouched.
// Plusargs: +VEC=<dir> +SEED=<n> +LATMIN=<cycles> +LATMAX=<cycles> +RGAP=<%> +ARSTALL=<%> +AWSTALL=<%>
//           +WSTALL=<%> +BDLY=<max cycles>
`timescale 1ns / 1ps
module tb_fwe_axi #(
    parameter int BURST = 64
);
  localparam int R = 4;

  logic clk = 0, rst = 1;
  always #1 clk = ~clk;

  // ---------------- DUT ----------------
  logic [12:0]  s_axil_awaddr = 0, s_axil_araddr = 0;
  logic         s_axil_awvalid = 0, s_axil_awready, s_axil_wvalid = 0, s_axil_wready, s_axil_bvalid;
  logic         s_axil_bready = 1, s_axil_arvalid = 0, s_axil_arready, s_axil_rvalid, s_axil_rready = 1;
  logic [31:0]  s_axil_wdata = 0, s_axil_rdata;
  logic [3:0]   s_axil_wstrb = 4'hf;
  logic [1:0]   s_axil_bresp, s_axil_rresp;

  logic [31:0]  m_axi_awaddr, m_axi_araddr;
  logic [7:0]   m_axi_awlen, m_axi_arlen;
  logic [2:0]   m_axi_awsize, m_axi_arsize, m_axi_awprot, m_axi_arprot;
  logic [1:0]   m_axi_awburst, m_axi_arburst;
  logic [3:0]   m_axi_awcache, m_axi_arcache;
  logic         m_axi_awvalid, m_axi_awready = 0, m_axi_wvalid, m_axi_wready = 0, m_axi_wlast;
  logic [255:0] m_axi_wdata, m_axi_rdata = 0;
  logic [31:0]  m_axi_wstrb;
  logic [1:0]   m_axi_bresp = 0, m_axi_rresp = 0;
  logic         m_axi_bvalid = 0, m_axi_bready, m_axi_arvalid, m_axi_arready = 0;
  logic         m_axi_rlast = 0, m_axi_rvalid = 0, m_axi_rready;
  logic [39:0]  mig_dbg = '0;

  fwe_axi_top #(.BURST(BURST)) dut (.*);

  // ---------------- settings ----------------
  string vec;
  int seed = 1, lat_min = 20, lat_max = 200, rgap = 20, arstall = 30, awstall = 30, wstall = 30, bdly = 40;
  int errors = 0;

  function automatic void fail(input string msg);
    errors++;
    if (errors <= 30) $display("ERROR [%0t] %s", $time, msg);
  endfunction

  // ---------------- AXI4 slave memory model ----------------
  logic [255:0] mem [longint];   // key: byte address / 32
  typedef struct { longint addr; int len; longint due; } burst_t;
  burst_t arq[$], awq[$];
  typedef struct { longint due; longint end_addr; } bresp_t;   // end_addr: byte address after the burst
  bresp_t bq[$];
  longint cyc = 0;
  int     r_beat = 0, w_beat = 0;
  longint ar_count = 0, aw_count = 0, b_count = 0, r_count = 0, w_count = 0, partial_strb = 0;
  // the region the current job may write; the last beat of a job may be partial
  longint res_lo = 0, res_hi = 0;
  // fault injection: one R beat or one B with nothing outstanding (what a DDR4 reset with traffic in flight
  // leaves behind), and RLAST inverted on the next R beat
  bit inj_r = 0, inj_b = 0, flip_rlast = 0, stray_r_out = 0, stray_b_out = 0;
  bit hold_ar = 0, hold_aw = 0;   // ARREADY / AWREADY held low
  // error responses: SLVERR on the first R beat read from [rresp_lo, rresp_hi), and on the write response of the
  // burst that ends the current result region
  bit inj_rresp = 0, inj_bresp = 0;
  longint rresp_lo = 0, rresp_hi = 0;
  // BRESP SLVERR on the burst ending at bresp_at instead (a chosen queue entry's last burst); -1: res_hi
  longint bresp_at = -1;
  // RLAST inverted on the first R beat read from [flip_lo[i], flip_hi[i]) (a chosen queue entry's reads)
  bit inj_flip[2] = '{0, 0};
  longint flip_lo[2] = '{0, 0}, flip_hi[2] = '{0, 0};

  // queued batches: every job's result region (when empty, the single region res_lo..res_hi applies)
  longint q_lo[$], q_hi[$];

  function automatic bit in_res(input longint a);
    if (q_lo.size() == 0) return (a >= res_lo) && (a + 32 <= res_hi);
    foreach (q_lo[i]) if (a >= q_lo[i] && a + 32 <= q_hi[i]) return 1;
    return 0;
  endfunction

  function automatic bit at_res_end(input longint e);
    if (q_lo.size() == 0) return e == res_hi;
    foreach (q_hi[i]) if (e == q_hi[i]) return 1;
    return 0;
  endfunction

  function automatic logic [255:0] mem_rd(input longint beat_addr);
    if (mem.exists(beat_addr)) return mem[beat_addr];
    return {8{32'hbad0_bad0}};
  endfunction

  function automatic void check_burst(input string ch, input logic [31:0] a, input logic [7:0] len,
                                      input logic [2:0] size, input logic [1:0] burst);
    if (size != 3'd5) fail($sformatf("%s size %0d", ch, size));
    if (burst != 2'b01) fail($sformatf("%s burst type %0d", ch, burst));
    if (a[4:0] != 0) fail($sformatf("%s address %08x not beat aligned", ch, a));
    if ((a & 32'hfff) + (32'(len) + 1) * 32 > 4096)
      fail($sformatf("%s burst at %08x len %0d crosses 4 KiB", ch, a, len + 1));
    if (32'(a) + (32'(len) + 1) * 32 > 32'h8000_0000) fail($sformatf("%s burst at %08x beyond 2 GiB", ch, a));
  endfunction

  always @(posedge clk) begin
    cyc <= cyc + 1;
    if (rst) begin
      // each process has its own RNG: seed this one too, or +SEED would not change the memory timing
      process::self().srandom(seed + 1);
      m_axi_arready <= 0; m_axi_awready <= 0; m_axi_wready <= 0; m_axi_rvalid <= 0; m_axi_bvalid <= 0;
    end else begin
      // ---- read address
      if (m_axi_arvalid && m_axi_arready) begin
        check_burst("AR", m_axi_araddr, m_axi_arlen, m_axi_arsize, m_axi_arburst);
        arq.push_back('{longint'(m_axi_araddr), int'(m_axi_arlen) + 1, cyc + $urandom_range(lat_max, lat_min)});
        ar_count++;
      end
      m_axi_arready <= !hold_ar && ($urandom_range(99) >= arstall);
      // ---- read data
      if (m_axi_rvalid && !m_axi_rready) fail("RREADY low while RVALID high");
      if (m_axi_rvalid && m_axi_rready) begin
        if (stray_r_out) stray_r_out = 0;
        else begin
          r_count++;
          r_beat++;
          if (r_beat == arq[0].len) begin
            void'(arq.pop_front());
            r_beat = 0;
          end
        end
      end
      if (m_axi_rvalid && !m_axi_rready) begin
        // hold
      end else if (inj_r && arq.size() == 0) begin
        m_axi_rvalid <= 1;
        m_axi_rdata  <= {8{32'hdead_beef}};
        m_axi_rlast  <= 1;
        m_axi_rresp  <= 2'b00;
        stray_r_out = 1;
        inj_r = 0;
      end else if (arq.size() > 0 && arq[0].due <= cyc && $urandom_range(99) >= rgap) begin
        longint ra;
        bit fl;
        ra = arq[0].addr + 32 * r_beat;
        fl = flip_rlast;
        for (int f = 0; f < 2; f++)
          if (inj_flip[f] && ra >= flip_lo[f] && ra < flip_hi[f]) begin
            fl = 1;
            inj_flip[f] = 0;
          end
        m_axi_rvalid <= 1;
        m_axi_rdata  <= mem_rd(ra / 32);
        m_axi_rlast  <= (r_beat == arq[0].len - 1) ^ fl;
        flip_rlast = 0;
        if (inj_rresp && ra >= rresp_lo && ra < rresp_hi) begin
          m_axi_rresp <= 2'b10;
          inj_rresp = 0;
        end else m_axi_rresp <= 2'b00;
      end else begin
        m_axi_rvalid <= 0;
        m_axi_rdata  <= 'x;
        m_axi_rresp  <= 2'b00;
      end
      // ---- write address
      if (m_axi_awvalid && m_axi_awready) begin
        check_burst("AW", m_axi_awaddr, m_axi_awlen, m_axi_awsize, m_axi_awburst);
        if (m_axi_awlen + 1 > 16) fail($sformatf("AW len %0d above 16", m_axi_awlen + 1));
        awq.push_back('{longint'(m_axi_awaddr), int'(m_axi_awlen) + 1, 0});
        aw_count++;
      end
      m_axi_awready <= !hold_aw && ($urandom_range(99) >= awstall);
      // ---- write data
      if (m_axi_wvalid && m_axi_wready) begin
        longint a;
        if (awq.size() == 0) fail("W beat without a pending AW");
        else begin
          a = awq[0].addr + 32 * w_beat;
          if (!in_res(a)) fail($sformatf("W beat at %08x outside the result area", a));
          if (m_axi_wlast != (w_beat == awq[0].len - 1)) fail($sformatf("WLAST wrong at beat %0d", w_beat));
          if (m_axi_wstrb != 32'hffff_ffff) begin
            partial_strb++;
            if (!at_res_end(a + 32)) fail($sformatf("partial WSTRB %08x not on the last beat", m_axi_wstrb));
            if (m_axi_wstrb != 32'h0000_ffff) fail($sformatf("unexpected WSTRB %08x", m_axi_wstrb));
          end
          begin
            logic [255:0] old;
            old = mem_rd(a / 32);
            for (int i = 0; i < 32; i++) if (m_axi_wstrb[i]) old[8*i +: 8] = m_axi_wdata[8*i +: 8];
            mem[a / 32] = old;
          end
          w_count++;
          w_beat++;
          if (w_beat == awq[0].len) begin
            bq.push_back('{cyc + $urandom_range(bdly, 1), awq[0].addr + 32 * awq[0].len});
            void'(awq.pop_front());
            w_beat = 0;
          end
        end
      end
      m_axi_wready <= (awq.size() > 0) && ($urandom_range(99) >= wstall);
      // ---- write response
      if (m_axi_bvalid && m_axi_bready) begin
        if (stray_b_out) stray_b_out = 0;
        else begin
          if (m_axi_bresp != 2'b00) inj_bresp = 0;
          void'(bq.pop_front());
          b_count++;
        end
      end
      if (inj_b && bq.size() == 0 && !stray_b_out) begin
        m_axi_bvalid <= 1;
        m_axi_bresp  <= 2'b00;
        stray_b_out = 1;
        inj_b = 0;
      end else begin
        m_axi_bvalid <= (bq.size() > 0) && (bq[0].due <= cyc);
        m_axi_bresp  <= (inj_bresp && bq.size() > 0 && bq[0].end_addr == ((bresp_at >= 0) ? bresp_at : res_hi))
                        ? 2'b10 : 2'b00;
      end
    end
  end

  // DONE must follow the last write response: check whenever STATUS.DONE rises for a job that ran.
  logic prev_done = 0;
  always @(negedge clk) begin
    if (dut.st_done && !prev_done && !dut.e_cfg) begin
      if (aw_count != b_count || awq.size() != 0 || bq.size() != 0)
        fail($sformatf("DONE with writes outstanding: aw=%0d b=%0d awq=%0d bq=%0d", aw_count, b_count,
                       awq.size(), bq.size()));
    end
    prev_done = dut.st_done;
  end

  // The activation copy must never write the half the dot core reads while the core runs a job (C_ACTWAIT):
  // checked on every act_buf write, whether or not the overwritten words would still have been read.
  always @(posedge clk) begin
    if (!rst && dut.d_busy
        && ((dut.u_dot.act_wr_en && dut.u_dot.act_wr_buf == dut.u_dot.sel_q)
            || (dut.u_dot.act_wd_en && dut.u_dot.act_wd_buf == dut.u_dot.sel_q)))
      fail($sformatf("activation write into half %0d while the dot core reads it", dut.u_dot.sel_q));
  end

  // ---------------- AXI-Lite driver (drive at negedge; ready signals depend on registers only) ----------------
  task automatic axil_write(input logic [12:0] a, input logic [31:0] d);
    bit aw_hs, w_hs, aw_done, w_done;
    int skew;
    @(negedge clk);
    s_axil_awaddr = a;
    s_axil_wdata = d;
    skew = $urandom_range(2);           // 0: together, 1: address first, 2: data first
    s_axil_awvalid = (skew != 2);
    s_axil_wvalid = (skew != 1);
    aw_done = 0;
    w_done = 0;
    while (!(aw_done && w_done)) begin
      aw_hs = s_axil_awvalid && s_axil_awready;
      w_hs = s_axil_wvalid && s_axil_wready;
      @(negedge clk);
      if (aw_hs) begin s_axil_awvalid = 0; aw_done = 1; end
      if (w_hs) begin s_axil_wvalid = 0; w_done = 1; end
      if (!aw_done && !s_axil_awvalid) s_axil_awvalid = 1;
      if (!w_done && !s_axil_wvalid) s_axil_wvalid = 1;
    end
    while (!s_axil_bvalid) @(negedge clk);
    @(negedge clk);
  endtask

  task automatic axil_read(input logic [12:0] a, output logic [31:0] d);
    @(negedge clk);
    s_axil_araddr = a;
    s_axil_arvalid = 1;
    while (!s_axil_arready) @(negedge clk);
    @(negedge clk);
    s_axil_arvalid = 0;
    while (!s_axil_rvalid) @(negedge clk);
    d = s_axil_rdata;
    @(negedge clk);
  endtask

  // register offsets
  localparam logic [12:0] A_ID = 13'h000, A_PARAMS = 13'h004, A_CTRL = 13'h008, A_STATUS = 13'h00C,
      A_W_BASE = 13'h010, A_W_LEN = 13'h014, A_NB = 13'h018, A_GROUPS = 13'h01C, A_ACT_SEL = 13'h020,
      A_ACT_BASE = 13'h024, A_ACT_NB = 13'h028, A_RES_BASE = 13'h02C, A_JOB_SEQ = 13'h030, A_SCRATCH = 13'h034,
      A_K = 13'h038, A_PARAMS2 = 13'h03C,
      A_CYC_TOTAL = 13'h040, A_CYC_ACT = 13'h044, A_CYC_W = 13'h048, A_BEATS_W = 13'h04C,
      A_STALL_DDR = 13'h050, A_STALL_OUT = 13'h054, A_RD_LAT = 13'h058, A_OUTST = 13'h05C, A_ROWS_WR = 13'h060,
      A_CYC_DRAIN = 13'h064, A_FREE_LO = 13'h070, A_FREE_HI = 13'h074,
      A_OUTST_SUM_LO = 13'h0A0, A_OUTST_SUM_HI = 13'h0A4, A_AR_STALL = 13'h0A8, A_CREDIT_STALL = 13'h0AC,
      A_R_GAP_CYC = 13'h0B0, A_R_GAP_CNT = 13'h0B4, A_R_GAP_MAX = 13'h0B8, A_MIG_STATUS = 13'h0BC,
      A_MIG_RDY_LOW = 13'h0C0, A_MIG_CMD_ACC = 13'h0C4, A_MIG_APP_STALL = 13'h0C8, A_MIG_SHIM_STARVE = 13'h0CC,
      A_MIG_SAXI_IDLE = 13'h0D0, A_MIG_RDV_GAP_CYC = 13'h0D4, A_MIG_RDV_GAP_CNT = 13'h0D8,
      A_MIG_RDV_GAP_MAX = 13'h0DC, A_MIG_REF_CYC = 13'h0E0, A_MIG_PER_CYC = 13'h0E4, A_MIG_ACT_CNT = 13'h0E8,
      A_MIG_CAS_STALL = 13'h0EC, A_MIG_HOL_STALL = 13'h0F0, A_MIG_BG0_CAS = 13'h0F4, A_MIG_BG1_CAS = 13'h0F8,
      A_MIG_TXN_FULL = 13'h0FC, A_MIG_CAS_FULL = 13'h100, A_MIG_FSM0_ACC = 13'h104, A_MIG_FSM1_ACC = 13'h108,
      A_MIG_FSM2_ACC = 13'h10C, A_MIG_FSM3_ACC = 13'h110, A_MIG_OUTST_SUM_LO = 13'h114,
      A_MIG_OUTST_SUM_HI = 13'h118, A_MIG_OUTST_MAX = 13'h11C, A_MIG_PRE_ACT_WAIT = 13'h120,
      A_MIG_PRE_CNT = 13'h124;

  // ---------------- jobs ----------------
  typedef struct {
    string name;
    int nb, groups, rows, beats;
    int cols;   // activation columns (milestone 2 K-column mode); results are row-major
    int reps;   // the weight stream holds the vector job's groups this many times over (results repeat too)
    longint w_base, act_base, res_base;
  } job_t;
  job_t jobs[$];

  function automatic int job_idx(input string name);
    foreach (jobs[i]) if (jobs[i].name == name) return i;
    $fatal(1, "jobs.txt has no '%s' job", name);
    return -1;
  endfunction

  // bytes of one activation blob (8*NB quant beats + ceil(NB/8) scale beats)
  function automatic longint blob_bytes(input int nb);
    return 32 * (8 * nb + (nb + 7) / 8);
  endfunction

  task automatic load_job(inout job_t jb);
    int fd, r, blob_words;
    logic [255:0] w;
    logic [511:0] q;
    logic [31:0] d;
    logic [255:0] sb;
    fd = $fopen({vec, "/", jb.name, ".w.hex"}, "r");
    if (fd == 0) $fatal(1, "missing %s.w.hex", jb.name);
    for (int i = 0; i < jb.beats; i++) begin
      r = $fscanf(fd, "%h\n", w);
      mem[jb.w_base / 32 + i] = w;
    end
    $fclose(fd);
    // activation, section 3.1 layout: qs (256 * nb bytes), then fp32 d per super-block padded to 32 bytes;
    // a K-column job holds cols such blobs back to back (docs/m2-kcolumn.md)
    fd = $fopen({vec, "/", jb.name, ".aq.hex"}, "r");
    blob_words = 8 * jb.nb + (jb.nb + 7) / 8;
    for (int c = 0; c < jb.cols; c++) begin
      for (int e = 0; e < 4 * jb.nb; e++) begin
        r = $fscanf(fd, "%h\n", q);
        mem[jb.act_base / 32 + c * blob_words + 2 * e] = q[255:0];
        mem[jb.act_base / 32 + c * blob_words + 2 * e + 1] = q[511:256];
      end
    end
    $fclose(fd);
    fd = $fopen({vec, "/", jb.name, ".ad.hex"}, "r");
    sb = '0;
    for (int c = 0; c < jb.cols; c++) begin
      for (int j = 0; j < jb.nb; j++) begin
        r = $fscanf(fd, "%h\n", d);
        sb[32 * (j % 8) +: 32] = d;
        if (j % 8 == 7 || j == jb.nb - 1) begin
          mem[jb.act_base / 32 + c * blob_words + 8 * jb.nb + j / 8] = sb;
          sb = '0;
        end
      end
    end
    $fclose(fd);
  endtask

  // counters across the run
  longint sum_beats = 0, sum_cyc_w = 0, sum_stall_ddr = 0, sum_stall_out = 0;
  int total_rows = 0, total_bad = 0, jobs_run = 0;
  int seq = 1;

  task automatic wait_done(output logic [31:0] st);
    int n = 0;
    do begin
      axil_read(A_STATUS, st);
      n++;
      if (n > 200000) $fatal(1, "DONE never rose");
    end while (!st[1]);
  endtask

  task automatic run_job(input job_t jb, input bit load, input bit sel, input string tag,
                         input logic [5:0] exp_err = 6'd0, input bit cmp = 1, input int k_ovr = 0);
    logic [31:0] st, v, cyc_w, beats_w, sd, so, lat, outst, rows_wr, ctot, cact, cdr;
    int fd, r, bad, rows_p, floats_p, nbeats, cols_eff;
    logic [31:0] e_cpu, e_gen;
    // k_ovr runs a job with fewer columns than the vector holds (the extra blobs are stale data whose
    // error flags must be masked); the expected-value compare is per jb.cols, so cmp must stay 0 then.
    cols_eff = (k_ovr > 0) ? k_ovr : jb.cols;
    if (k_ovr > 0 && cmp) fail("k_ovr with cmp");
    rows_p = jb.groups * R;
    floats_p = rows_p * cols_eff;
    nbeats = (floats_p + 7) / 8;
    // poison the result area (one beat further than written, to catch overruns)
    for (int b = 0; b <= nbeats; b++) mem[jb.res_base / 32 + b] = {8{32'h5a5a_5a5a}};
    res_lo = jb.res_base;
    res_hi = jb.res_base + 32 * nbeats;
    axil_write(A_W_BASE, jb.w_base[31:0]);
    axil_write(A_W_LEN, 32'(jb.beats * 32));
    axil_write(A_NB, 32'(jb.nb));
    axil_write(A_GROUPS, 32'(jb.groups));
    axil_write(A_K, 32'(cols_eff));
    axil_write(A_ACT_SEL, 32'(sel));
    axil_write(A_ACT_BASE, jb.act_base[31:0]);
    axil_write(A_ACT_NB, 32'(jb.nb));
    axil_write(A_RES_BASE, jb.res_base[31:0]);
    axil_write(A_JOB_SEQ, 32'(seq));
    axil_write(A_CTRL, load ? 32'h3 : 32'h1);
    wait_done(st);
    if (st[7:2] != exp_err) fail($sformatf("%s %s: error bits %06b, expected %06b", jb.name, tag, st[7:2], exp_err));
    if (st[31:16] != 16'(seq)) fail($sformatf("%s %s: JOB_SEQ echo %0d, expected %0d", jb.name, tag, st[31:16], seq));
    if (st[0]) fail($sformatf("%s %s: BUSY with DONE", jb.name, tag));
    seq++;
    axil_read(A_CYC_TOTAL, ctot);
    axil_read(A_CYC_ACT, cact);
    axil_read(A_CYC_W, cyc_w);
    axil_read(A_BEATS_W, beats_w);
    axil_read(A_STALL_DDR, sd);
    axil_read(A_STALL_OUT, so);
    axil_read(A_RD_LAT, lat);
    axil_read(A_OUTST, outst);
    axil_read(A_ROWS_WR, rows_wr);
    axil_read(A_CYC_DRAIN, cdr);
    if (beats_w != jb.beats) fail($sformatf("%s %s: BEATS_W %0d expected %0d", jb.name, tag, beats_w, jb.beats));
    if (rows_wr != floats_p) fail($sformatf("%s %s: ROWS_WR %0d expected %0d", jb.name, tag, rows_wr, floats_p));
    if (outst > 512) fail($sformatf("%s %s: OUTST_MAX %0d above the FIFO depth", jb.name, tag, outst));
    if (!load && cact != 0) fail($sformatf("%s %s: CYC_ACT %0d without LOAD_ACT", jb.name, tag, cact));
    // compare: result floats are row-major (row 0 columns 0..cols-1, ...); the exp file holds one line per
    // (padded row, column), so a repeated weight stream repeats whole row groups
    bad = 0;
    if (cmp) begin
      logic [31:0] exp_rows[$];
      int exp_rows_real;
      exp_rows_real = rows_p / jb.reps * jb.cols;
      fd = $fopen({vec, "/", jb.name, ".exp.hex"}, "r");
      for (int i = 0; i < exp_rows_real; i++) begin
        r = $fscanf(fd, "%h %h\n", e_cpu, e_gen);
        exp_rows.push_back(e_cpu);
      end
      $fclose(fd);
      for (int i = 0; i < floats_p; i++) begin
        logic [255:0] b;
        logic [31:0] got;
        int exp_i;
        exp_i = ((i / jb.cols) % (rows_p / jb.reps)) * jb.cols + (i % jb.cols);
        b = mem_rd(jb.res_base / 32 + i / 8);
        got = b[32 * (i % 8) +: 32];
        if (got !== exp_rows[exp_i]) begin
          bad++;
          if (bad <= 5) fail($sformatf("%s %s float %0d (row %0d col %0d): got %08x expected %08x", jb.name, tag,
                                       i, i / jb.cols, i % jb.cols, got, exp_rows[exp_i]));
        end
      end
    end
    begin
      logic [255:0] b;
      for (int i = floats_p; i < 8 * nbeats; i++) begin
        b = mem_rd(jb.res_base / 32 + i / 8);
        if (b[32 * (i % 8) +: 32] !== 32'h5a5a_5a5a) fail($sformatf("%s %s: bytes after the last row written", jb.name, tag));
      end
      b = mem_rd(jb.res_base / 32 + nbeats);
      if (b !== {8{32'h5a5a_5a5a}}) fail($sformatf("%s %s: beat after the result area written", jb.name, tag));
    end
    total_bad += bad;
    total_rows += floats_p;
    jobs_run++;
    sum_beats += beats_w;
    sum_cyc_w += cyc_w;
    sum_stall_ddr += sd;
    sum_stall_out += so;
    $display("  %-8s %-9s sel=%0d cols=%0d rows=%3d bad=%0d beats=%5d cyc_w=%5d beats/cyc=%.3f stall_ddr=%0d stall_out=%0d rd_lat=%0d outst_max=%0d cyc_act=%0d drain=%0d total=%0d",
             jb.name, tag, sel, cols_eff, rows_p, bad, beats_w, cyc_w, real'(beats_w) / real'(cyc_w > 0 ? cyc_w : 1), sd, so,
             lat, outst, cact, cdr, ctot);
  endtask

  // A configuration the engine must refuse: DONE and ERR_CFG at once, no AXI traffic.
  task automatic bad_cfg(input job_t jb, input string what, input logic [31:0] w_base, input logic [31:0] w_len,
                         input logic [31:0] nb, input logic [31:0] groups, input logic [31:0] act_base,
                         input logic [31:0] res_base, input bit load, input int act_nb = -1, input int k = 1);
    logic [31:0] st;
    longint ar0, aw0;
    ar0 = ar_count;
    aw0 = aw_count;
    axil_write(A_W_BASE, w_base);
    axil_write(A_W_LEN, w_len);
    axil_write(A_NB, nb);
    axil_write(A_GROUPS, groups);
    axil_write(A_K, 32'(k));
    axil_write(A_ACT_BASE, act_base);
    axil_write(A_ACT_NB, 32'(act_nb < 0 ? jb.nb : act_nb));
    axil_write(A_RES_BASE, res_base);
    axil_write(A_JOB_SEQ, 32'(seq));
    axil_write(A_CTRL, load ? 32'h3 : 32'h1);
    wait_done(st);
    if (!st[6]) fail($sformatf("bad config '%s' not refused (STATUS %08x)", what, st));
    if (st[5:2] != 0) fail($sformatf("bad config '%s': other error bits %08x", what, st));
    if (st[31:16] != 16'(seq)) fail($sformatf("bad config '%s': JOB_SEQ echo %0d", what, st[31:16]));
    repeat (50) @(posedge clk);
    if (ar_count != ar0 || aw_count != aw0) fail($sformatf("bad config '%s' made AXI traffic", what));
    seq++;
    $display("  refused: %s", what);
  endtask


  // ---------------- descriptor queue (docs/m3-pipelined-engine.md) ----------------
  localparam logic [12:0] A_Q_BASE = 13'h080, A_Q_COUNT = 13'h084, A_Q_CTRL = 13'h088, A_Q_STATUS = 13'h08C,
      A_Q_PARAMS = 13'h090, A_Q_ERRS = 13'h094, A_Q_REC = 13'h1000;
  localparam int QDEPTH = 512;
  localparam longint DESC_BASE = 64'h7E00_0020;   // descriptor arrays: 32-byte aligned, not 4 KiB aligned
  localparam longint QRES_BASE = 64'h7F00_0000;   // queued result slots, 4 KiB each (512 slots = 2 MiB)

  function automatic logic [255:0] mk_desc(input job_t jb, input bit load, input bit sel, input int k,
                                           input int seq);
    logic [255:0] d;
    d = '0;
    d[31:0]    = jb.w_base[31:0];
    d[63:32]   = 32'(jb.beats * 32);
    d[95:64]   = jb.act_base[31:0];
    d[127:96]  = jb.res_base[31:0];
    d[135:128] = 8'(jb.nb);
    d[143:136] = 8'(jb.nb);
    d[151:144] = 8'(k);
    d[152]     = sel;
    d[153]     = load;
    d[175:160] = 16'(jb.groups);
    d[223:192] = 32'(seq);
    return d;
  endfunction

  // The batch being built or run, one entry per job in parallel queues (XSIM mishandles queues of structs).
  int           q_ji[$];               // vector job index
  longint       q_res[$], q_act[$];    // result slot and activation address of the entry
  bit           q_load[$], q_sel[$], q_cmp[$], q_rawon[$];
  int           q_k[$];                // columns (<= the vector's; compared against its leading columns)
  logic [5:0]   q_err[$];              // expected record error bits (STATUS [7:2] order)
  logic [255:0] q_raw[$];              // descriptor used as is when q_rawon (refused-configuration tests)

  function automatic void qclear();
    q_ji.delete(); q_res.delete(); q_act.delete(); q_load.delete(); q_sel.delete(); q_cmp.delete();
    q_rawon.delete(); q_k.delete(); q_err.delete(); q_raw.delete();
  endfunction

  function automatic void qadd(input job_t jb, input bit load, input bit sel, input int k = 0,
                               input logic [5:0] exp_err = 6'd0, input bit cmp = 1);
    q_ji.push_back(job_idx(jb.name));
    q_res.push_back(jb.res_base);
    q_act.push_back(jb.act_base);
    q_load.push_back(load);
    q_sel.push_back(sel);
    q_k.push_back((k > 0) ? k : jb.cols);
    q_err.push_back(exp_err);
    q_cmp.push_back(cmp);
    q_rawon.push_back(0);
    q_raw.push_back('0);
  endfunction

  function automatic job_t ent_job(input int i);
    job_t j;
    j = jobs[q_ji[i]];
    j.res_base = q_res[i];
    j.act_base = q_act[i];
    return j;
  endfunction

  // Compare a job's results (row-major, k columns) with the expected file (row-major, jb.cols columns, so a
  // job run with k < jb.cols compares its k leading columns) and check that nothing past them was written.
  function automatic int check_res(input job_t jb, input int k, input string tag, input bit cmp);
    int fd, r, bad, rows_p, floats_p, nbeats;
    logic [31:0] e_cpu, e_gen;
    logic [31:0] exp_rows[$];
    logic [255:0] b;
    rows_p = jb.groups * R;
    floats_p = rows_p * k;
    nbeats = (floats_p + 7) / 8;
    bad = 0;
    if (cmp) begin
      fd = $fopen({vec, "/", jb.name, ".exp.hex"}, "r");
      for (int i = 0; i < rows_p / jb.reps * jb.cols; i++) begin
        r = $fscanf(fd, "%h %h\n", e_cpu, e_gen);
        exp_rows.push_back(e_cpu);
      end
      $fclose(fd);
      for (int i = 0; i < floats_p; i++) begin
        logic [31:0] got;
        int exp_i;
        exp_i = ((i / k) % (rows_p / jb.reps)) * jb.cols + (i % k);
        b = mem_rd(jb.res_base / 32 + i / 8);
        got = b[32 * (i % 8) +: 32];
        if (got !== exp_rows[exp_i]) begin
          bad++;
          if (bad <= 5) fail($sformatf("%s %s float %0d (row %0d col %0d): got %08x expected %08x", jb.name, tag,
                                       i, i / k, i % k, got, exp_rows[exp_i]));
        end
      end
    end
    for (int i = floats_p; i < 8 * nbeats; i++) begin
      b = mem_rd(jb.res_base / 32 + i / 8);
      if (b[32 * (i % 8) +: 32] !== 32'h5a5a_5a5a) fail($sformatf("%s %s: bytes after the last row written", jb.name, tag));
    end
    b = mem_rd(jb.res_base / 32 + nbeats);
    if (b !== {8{32'h5a5a_5a5a}}) fail($sformatf("%s %s: beat after the result area written", jb.name, tag));
    return bad;
  endfunction

  function automatic void poison_res(input job_t jb, input int k);
    int nbeats;
    nbeats = (jb.groups * R * k + 7) / 8;
    for (int b = 0; b <= nbeats; b++) mem[jb.res_base / 32 + b] = {8{32'h5a5a_5a5a}};
    q_lo.push_back(jb.res_base);
    q_hi.push_back(jb.res_base + 32 * nbeats);
  endfunction

  longint q_cycles_sum = 0, q_wbeats_sum = 0;

  // Wait until the batch being started runs and has written n records (n_done still shows the previous batch
  // until the START lands).
  task automatic wait_records(input int n);
    while (!dut.busy) @(posedge clk);
    while (dut.n_done < n) @(posedge clk);
  endtask

  // Run a batch from the descriptor queue: descriptors at DESC_BASE, one record per job, results compared.
  // Returns the batch's CYC_TOTAL.
  longint q_wbeats;

  task automatic run_queue(input string tag, output longint cycles);
    queue_start();
    queue_finish(tag, cycles);
  endtask

  task automatic queue_start();
    longint wbeats;
    q_lo.delete();
    q_hi.delete();
    wbeats = 0;
    foreach (q_ji[i]) begin
      if (!q_rawon[i]) begin
        mem[DESC_BASE / 32 + i] = mk_desc(ent_job(i), q_load[i], q_sel[i], q_k[i], seq + i);
        poison_res(ent_job(i), q_k[i]);
        if (q_err[i][4] == 0) wbeats += jobs[q_ji[i]].beats;
      end else begin
        logic [255:0] d;
        d = q_raw[i];
        d[223:192] = 32'(seq + i);
        mem[DESC_BASE / 32 + i] = d;
      end
    end
    q_wbeats = wbeats;
    axil_write(A_Q_BASE, DESC_BASE[31:0]);
    axil_write(A_Q_COUNT, 32'(q_ji.size()));
    axil_write(A_Q_CTRL, 32'h1);
  endtask

  // stray R/B beats expected during the batch (Q_STATUS.ERR, Q_ERRS [7]), and STATUS [7] (sticky ERR_STRAY)
  bit q_stray_exp = 0, st_stray_exp = 0;

  task automatic queue_finish(input string tag, output longint cycles);
    logic [31:0] st, v, ctot, beats_w, cyc_w, sd, rows_wr;
    logic [5:0] ee, got, or_err;
    int bad, n_err;
    do axil_read(A_Q_STATUS, st); while (!st[1]);
    if (st[0]) fail($sformatf("queue %s: BUSY with DONE", tag));
    if (st[3]) fail($sformatf("queue %s: FETCH_ERR", tag));
    if (st[31:16] != 16'(q_ji.size())) fail($sformatf("queue %s: %0d records, expected %0d", tag, st[31:16], q_ji.size()));
    n_err = 0;
    or_err = 0;
    foreach (q_ji[i]) begin
      or_err |= q_err[i];
      axil_read(A_Q_REC + 13'(4 * i), v);
      if (v[31:16] != 16'(seq + i)) fail($sformatf("queue %s job %0d: record seq %0d, expected %0d", tag, i, v[31:16], seq + i));
      if (!v[1]) fail($sformatf("queue %s job %0d: record without DONE (%08x)", tag, i, v));
      ee = q_err[i];
      got = v[7:2];
      if (got != ee)
        fail($sformatf("queue %s job %0d (%s): record %08x errors %06b, expected %06b", tag, i, jobs[q_ji[i]].name, v, got, ee));
      if (ee != 0) n_err++;
    end
    if (st[2] != ((n_err != 0) || q_stray_exp))
      fail($sformatf("queue %s: Q_STATUS.ERR %0d with %0d error records, stray %0d", tag, st[2], n_err, q_stray_exp));
    axil_read(A_Q_ERRS, v);
    if (v[7:2] != (or_err | {q_stray_exp, 5'd0}))
      fail($sformatf("queue %s: Q_ERRS %08x, expected %06b", tag, v, or_err | {q_stray_exp, 5'd0}));
    // STATUS shows the batch's last job (CSR view)
    axil_read(A_STATUS, v);
    if (!v[1] || v[0]) fail($sformatf("queue %s: STATUS %08x after the batch", tag, v));
    if (v[31:16] != 16'(seq + q_ji.size() - 1)) fail($sformatf("queue %s: STATUS seq %0d", tag, v[31:16]));
    ee = q_err[q_ji.size() - 1] | {st_stray_exp, 5'd0};
    got = v[7:2];
    if (got != ee) fail($sformatf("queue %s: STATUS errors %06b", tag, got));
    bad = 0;
    foreach (q_ji[i]) begin
      if (q_rawon[i] || q_err[i][4]) continue;
      bad += check_res(ent_job(i), q_k[i], $sformatf("%s[%0d]", tag, i), q_cmp[i]);
      if (q_cmp[i]) begin
        total_rows += jobs[q_ji[i]].groups * R * q_k[i];
        jobs_run++;
      end
    end
    total_bad += bad;
    axil_read(A_CYC_TOTAL, ctot);
    axil_read(A_BEATS_W, beats_w);
    axil_read(A_CYC_W, cyc_w);
    axil_read(A_STALL_DDR, sd);
    axil_read(A_ROWS_WR, rows_wr);
    if (beats_w != q_wbeats) fail($sformatf("queue %s: BEATS_W %0d expected %0d", tag, beats_w, q_wbeats));
    cycles = ctot;
    $display("  queue %-12s jobs=%3d bad=%0d err_records=%0d cycles=%0d weight_beats=%0d beats/cycle=%.3f stall_ddr=%0d floats=%0d",
             tag, q_ji.size(), bad, n_err, ctot, beats_w, real'(beats_w) / real'(ctot), sd, rows_wr);
    seq += q_ji.size();
    q_lo.delete();
    q_hi.delete();
  endtask

  // A refused queue configuration: FETCH_ERR and DONE at once, no AXI traffic, no records.
  task automatic bad_queue(input longint base, input int count, input string what);
    logic [31:0] st;
    longint ar0, aw0;
    ar0 = ar_count;
    aw0 = aw_count;
    axil_write(A_Q_BASE, base[31:0]);
    axil_write(A_Q_COUNT, 32'(count));
    axil_write(A_Q_CTRL, 32'h1);
    do axil_read(A_Q_STATUS, st); while (!st[1]);
    if (!st[3] || st[31:16] != 0) fail($sformatf("bad queue '%s': Q_STATUS %08x", what, st));
    repeat (50) @(posedge clk);
    if (ar_count != ar0 || aw_count != aw0) fail($sformatf("bad queue '%s' made AXI traffic", what));
    $display("  refused queue: %s", what);
  endtask

  initial begin
    int fj, r, nb, groups, rows, beats, cols;
    string name;
    logic [31:0] v, st;
    if (!$value$plusargs("VEC=%s", vec)) vec = "vectors";
    if ($value$plusargs("SEED=%d", seed)) process::self().srandom(seed);
    void'($value$plusargs("LATMIN=%d", lat_min));
    void'($value$plusargs("LATMAX=%d", lat_max));
    void'($value$plusargs("RGAP=%d", rgap));
    void'($value$plusargs("ARSTALL=%d", arstall));
    void'($value$plusargs("AWSTALL=%d", awstall));
    void'($value$plusargs("WSTALL=%d", wstall));
    void'($value$plusargs("BDLY=%d", bdly));
    $display("tb_fwe_axi: vectors=%s seed=%0d BURST=%0d latency=%0d..%0d rgap=%0d%% arstall=%0d%% awstall=%0d%% wstall=%0d%% bdly<=%0d",
             vec, seed, BURST, lat_min, lat_max, rgap, arstall, awstall, wstall, bdly);

    // jobs: weights in 1 MiB slots from 16 MiB (4 KiB aligned); activations 32-byte aligned but not 4 KiB
    // aligned, so the activation copy has bursts cut at 4 KiB, in 256 KiB slots (a K = 4, NB = 128 region
    // is 133,120 bytes); results in 64 KiB slots near the top of DDR4
    fj = $fopen({vec, "/jobs.txt"}, "r");
    if (fj == 0) $fatal(1, "missing jobs.txt");
    while (!$feof(fj)) begin
      job_t jb;
      r = $fscanf(fj, "%s %d %d %d %d %d\n", name, nb, groups, rows, beats, cols);
      if (r != 6) break;
      jb.name = name; jb.nb = nb; jb.groups = groups; jb.rows = rows; jb.beats = beats;
      jb.cols = cols; jb.reps = 1;
      jb.w_base = 64'h0100_0000 + 64'h0010_0000 * jobs.size();
      jb.act_base = 64'h7F80_0000 + 64'h0004_0000 * jobs.size() + 64'h7E0;
      jb.res_base = 64'h7FF8_0000 + 64'h0001_0000 * (jobs.size() % 8);
      jobs.push_back(jb);
    end
    $fclose(fj);
    // the last job's weights end exactly at 2 GiB (bounds check at its limit)
    jobs[jobs.size() - 1].w_base = 64'h8000_0000 - ((64'(jobs[jobs.size() - 1].beats) * 32 + 4095) / 4096) * 4096;
    foreach (jobs[i]) load_job(jobs[i]);

    repeat (5) @(posedge clk);
    if (s_axil_awready || s_axil_wready || s_axil_arready) fail("AXI-Lite ready while in reset");
    @(negedge clk);
    rst = 0;
    repeat (5) @(posedge clk);

    axil_read(A_ID, v);
    if (v != 32'h4657_4531) fail($sformatf("ID %08x", v));
    axil_read(A_PARAMS, v);
    $display("  ID ok, PARAMS %08x (R=%0d LAT=%0d log2 FDEPTH=%0d NB_MAX=%0d)", v, v[7:0], v[15:8], v[23:16], v[31:24]);
    if (v[31:24] != 8'd128) fail("NB_MAX not 128");
    axil_read(A_PARAMS2, v);
    $display("  PARAMS2 %08x (K_MAX=%0d)", v, v[7:0]);
    if (v[7:0] != 8'd4) fail("K_MAX not 4");
    axil_write(A_SCRATCH, 32'hcafe_f00d);
    axil_read(A_SCRATCH, v);
    if (v != 32'hcafe_f00d) fail($sformatf("SCRATCH %08x", v));
    axil_read(13'h1ffc, v);
    if (v != 0) fail("unmapped register not zero");
    axil_read(A_STATUS, v);
    if (v[1:0] != 0) fail($sformatf("STATUS after reset %08x", v));
    // a resident job needs its half loaded with at least NB blocks; nothing is loaded after reset
    axil_write(A_ACT_SEL, 32'd0);
    bad_cfg(jobs[1], "resident half not loaded since reset", jobs[1].w_base, jobs[1].beats * 32, jobs[1].nb,
            jobs[1].groups, jobs[1].act_base, jobs[1].res_base, 0);

    // every job with LOAD_ACT, then again from the resident activation (the 'ovf*' jobs are flag tests
    // with an expected ERR_SPECIAL, run in their own block below)
    foreach (jobs[i]) begin
      if (jobs[i].name.substr(0, 2) == "ovf") continue;
      run_job(jobs[i], 1, i % 2, "load");
      run_job(jobs[i], 0, i % 2, "resident");
    end
    // two activations resident at once: load A into half 0 and B into half 1, then run A, B without loading
    run_job(jobs[1], 1, 0, "load");
    run_job(jobs[2], 1, 1, "load");
    run_job(jobs[1], 0, 0, "pingpong");
    run_job(jobs[2], 0, 1, "pingpong");

    // refused configurations
    begin
      job_t j;
      longint wl;
      j = jobs[1];
      wl = j.beats * 32;
      if (j.nb < 2 || j.nb >= 128) fail($sformatf("vector job 1 needs 2 <= nb < 128 (nb %0d)", j.nb));
      // half 0 then holds j.nb blocks, so the resident cases below are refused for their own reason only
      run_job(j, 1, 0, "prime");
      bad_cfg(j, "W_LEN + 544", j.w_base, wl + 544, j.nb, j.groups, j.act_base, j.res_base, 1);
      bad_cfg(j, "W_BASE not 4 KiB aligned", j.w_base + 32, wl, j.nb, j.groups, j.act_base, j.res_base, 1);
      bad_cfg(j, "NB = 0", j.w_base, wl, 0, j.groups, j.act_base, j.res_base, 1);
      bad_cfg(j, "NB = 129", j.w_base, 129 * 544 * j.groups, 129, j.groups, j.act_base, j.res_base, 0);
      bad_cfg(j, "NB = 256 (register keeps 8 bits)", j.w_base, wl, 256 + j.nb, j.groups, j.act_base, j.res_base, 0);
      bad_cfg(j, "GROUPS = 0", j.w_base, 0, j.nb, 0, j.act_base, j.res_base, 0);
      bad_cfg(j, "RES_BASE not 4 KiB aligned", j.w_base, wl, j.nb, j.groups, j.act_base, j.res_base + 32'h800, 0);
      bad_cfg(j, "ACT_BASE not 32-byte aligned", j.w_base, wl, j.nb, j.groups, j.act_base + 16, j.res_base, 1);
      bad_cfg(j, "weights beyond 2 GiB", 32'h7FFF_F000, wl, j.nb, j.groups, j.act_base, j.res_base, 1);
      // 300 groups = 1,200 rows = 4,800 bytes: does not fit in the last 4 KiB
      bad_cfg(j, "result beyond 2 GiB", j.w_base, 300 * j.nb * 544, j.nb, 300, j.act_base, 32'h7FFF_F000, 0);
      bad_cfg(j, "result overlaps the weights", j.w_base, wl, j.nb, j.groups, j.act_base,
              j.w_base[31:0] + ((wl / 2) & ~32'hfff), 0);
      // Both regions start at the same 4 KiB-aligned address, so they overlap whatever the activation offset
      // (j.act_base may sit further into its page than the result region reaches).
      bad_cfg(j, "result overlaps the activation", j.w_base, wl, j.nb, j.groups, j.act_base[31:0] & ~32'hfff,
              j.act_base[31:0] & ~32'hfff, 1);
      bad_cfg(j, "ACT_NB below NB with LOAD_ACT", j.w_base, wl, j.nb, j.groups, j.act_base, j.res_base, 1, j.nb - 1);
      bad_cfg(j, "NB above the resident activation", j.w_base, j.groups * (j.nb + 1) * 544, j.nb + 1, j.groups,
              j.act_base, j.res_base, 0);
      // K-column refusals (docs/m2-kcolumn.md): the K register range, and resident columns that a past load
      // did not cover (they would read stale data)
      bad_cfg(j, "K = 0", j.w_base, wl, j.nb, j.groups, j.act_base, j.res_base, 1, -1, 0);
      bad_cfg(j, "K = 5 above K_MAX", j.w_base, wl, j.nb, j.groups, j.act_base, j.res_base, 1, -1, 5);
      bad_cfg(j, "K = 256 (register keeps 3 bits)", j.w_base, wl, j.nb, j.groups, j.act_base, j.res_base, 1,
              -1, 256);
      // K read-back: in range reads back, 0 or above K_MAX reads back 0; CTRL.CLEAR (idle) returns K to 1
      begin
        logic [31:0] kv;
        for (int k = 0; k <= 9; k++) begin
          axil_write(A_K, 32'(k));
          axil_read(A_K, kv);
          if (kv != ((k >= 1 && k <= 4) ? 32'(k) : 32'd0)) fail($sformatf("K wrote %0d read back %0d", k, kv));
        end
        axil_write(A_K, 32'd3);
        axil_write(A_CTRL, 32'h4);
        axil_read(A_K, kv);
        if (kv != 32'd1) fail($sformatf("K after CLEAR %0d (expected 1)", kv));
      end
      // load k4096x2's 2 columns into half 1, then a K = 4 resident job is refused
      begin
        job_t j2;
        j2 = jobs[job_idx("k4096x2")];
        run_job(j2, 1, 1, "prime-k2");
        bad_cfg(j2, "K above the resident columns", j2.w_base, j2.beats * 32, j2.nb, j2.groups, j2.act_base,
                j2.res_base, 0, -1, 4);
      end
    end
    axil_write(A_CTRL, 32'h4);
    axil_read(A_STATUS, st);
    if (st[6:1] != 0) fail($sformatf("CLEAR left STATUS %08x", st));

    // START while busy is ignored: the second START must not start a second job
    begin
      job_t j;
      j = jobs[3];
      run_job(j, 1, 0, "first");
      // run_job waits for DONE; now start one job and hit START again while it runs
      axil_write(A_JOB_SEQ, 32'(seq));
      axil_write(A_CTRL, 32'h1);
      axil_read(A_STATUS, st);
      if (!st[0]) fail("not BUSY right after START");
      axil_write(A_JOB_SEQ, 32'(seq + 1000));
      axil_write(A_CTRL, 32'h1);
      wait_done(st);
      if (st[31:16] != 16'(seq)) fail($sformatf("START while busy started a job (seq %0d)", st[31:16]));
      repeat (100) @(posedge clk);
      axil_read(A_STATUS, st);
      if (st[0]) fail("a second job started after START while busy");
      seq++;
    end

    // stray R and B beats (left over from a reset with traffic in flight): dropped, sticky ERR_STRAY, the next
    // job is still bit-exact; START does not clear ERR_STRAY, CLEAR does
    inj_r = 1;
    repeat (20) @(posedge clk);
    inj_b = 1;
    repeat (20) @(posedge clk);
    if (inj_r || inj_b) fail("stray beats not injected");
    axil_read(A_STATUS, st);
    if (!st[7]) fail($sformatf("ERR_STRAY not set after stray beats (STATUS %08x)", st));
    run_job(jobs[2], 1, 0, "stray", 6'b100000);
    axil_write(A_CTRL, 32'h4);
    axil_read(A_STATUS, st);
    if (st[7:1] != 0) fail($sformatf("CLEAR left STATUS %08x", st));
    run_job(jobs[2], 0, 0, "cleared");
    // A stray R while the job's first AR waits for ARREADY, and a stray B while its first AW waits for AWREADY:
    // neither may be taken for the job's own response.
    begin
      longint n0;
      hold_ar = 1;
      repeat (5) @(posedge clk);
      n0 = ar_count;
      fork
        run_job(jobs[2], 1, 0, "stray-r-ar", 6'b100000);
        begin
          wait (m_axi_arvalid);
          repeat (5) @(posedge clk);
          inj_r = 1;
          wait (!inj_r && !stray_r_out);
          repeat (5) @(posedge clk);
          if (!m_axi_arvalid || ar_count != n0) fail("first AR not held during the stray R");
          hold_ar = 0;
        end
      join
      axil_write(A_CTRL, 32'h4);
      hold_aw = 1;
      repeat (5) @(posedge clk);
      n0 = aw_count;
      fork
        run_job(jobs[2], 0, 0, "stray-b-aw", 6'b100000);
        begin
          wait (m_axi_awvalid);
          repeat (5) @(posedge clk);
          inj_b = 1;
          wait (!inj_b && !stray_b_out);
          repeat (5) @(posedge clk);
          if (!m_axi_awvalid || aw_count != n0) fail("first AW not held during the stray B");
          hold_aw = 0;
        end
      join
      axil_write(A_CTRL, 32'h4);
    end
    // RLAST on the wrong beat: ERR_INTERNAL, data still in order
    flip_rlast = 1;
    run_job(jobs[3], 1, 1, "rlast", 6'b000100);
    axil_write(A_CTRL, 32'h4);

    // A dot-core error must not leak into the next job: the core's sticky flags still show the previous job until
    // it is started again, several states after START. A NaN activation scale raises ERR_SPECIAL; the following
    // clean job must report no error, after START alone and after CLEAR.
    begin
      job_t j;
      longint sa;
      logic [255:0] keep, nan;
      j = jobs[1];
      sa = j.act_base / 32 + 8 * j.nb;
      keep = mem_rd(sa);
      nan = keep;
      nan[31:0] = 32'h7fc0_0000;
      mem[sa] = nan;
      run_job(j, 1, 0, "nan", 6'b000001, 0);
      mem[sa] = keep;
      run_job(j, 1, 0, "after-nan");
      mem[sa] = nan;
      run_job(j, 1, 1, "nan", 6'b000001, 0);
      mem[sa] = keep;
      axil_write(A_CTRL, 32'h4);
      axil_read(A_STATUS, st);
      if (st[7:1] != 0) fail($sformatf("CLEAR left STATUS %08x", st));
      run_job(j, 1, 1, "cleared");
    end

    // ERR_SPECIAL per column (docs/m2-kcolumn.md): a NaN scale in column 1 of a K = 2 job raises it; the
    // same stale NaN is masked when the job runs with K = 1 (columns at or above K are inactive).
    begin
      job_t j;
      longint sa;
      logic [255:0] keep, nan;
      j = jobs[job_idx("k4096x2")];
      sa = (j.act_base + blob_bytes(j.nb)) / 32 + 8 * j.nb;  // column 1's first scale beat
      keep = mem_rd(sa);
      nan = keep;
      nan[31:0] = 32'h7fc0_0000;
      mem[sa] = nan;
      run_job(j, 1, 0, "nan-col1", 6'b000001, 0);
      mem[sa] = keep;
      run_job(j, 0, 0, "nan-col1-k1", 6'b000000, 0, 1);
    end

    // Row-reduce overflow (docs/m2-kcolumn.md): every lane partial is finite, but the level-1 lane-pair
    // adds overflow to -Inf, so ERR_SPECIAL must come from rr_special even though no FMA unit sets its
    // flag. K = 1 (the shape that regressed against main when rr_special_c was undriven), then K = 2 with
    // the overflow blob in column 1; at K = 1 the stale column-1 overflow is masked.
    begin
      job_t j1, j2;
      j1 = jobs[job_idx("ovfk1")];
      j2 = jobs[job_idx("ovfk2")];
      run_job(j1, 1, 0, "ovf-k1", 6'b000001, 0);
      run_job(j2, 1, 0, "ovf-k2", 6'b000001, 0);
      run_job(j2, 0, 0, "ovf-k2-res", 6'b000001, 0);
      run_job(j2, 0, 0, "ovf-k1-masked", 6'b000000, 0, 1);
    end

    // SLVERR on an activation read, a weight read and the job's last write response: each sets ERR_AXI, DONE still
    // waits for the last write response (the memory model checks that), and the next START or an idle CLEAR clears
    // it. The model still returns the right data, so the results are compared as usual.
    begin
      job_t j;
      j = jobs[1];
      // A failed activation copy poisons its half: the resident job after it reports ERR_AXI too, a weight
      // SLVERR does not poison, a clean load clears the poison and so does an idle CLEAR.
      rresp_lo = j.act_base;
      rresp_hi = j.act_base + 32 * 8 * j.nb;
      inj_rresp = 1;
      run_job(j, 1, 0, "rresp-act", 6'b001000);
      if (inj_rresp) fail("activation SLVERR not injected");
      run_job(j, 0, 0, "poisoned", 6'b001000);
      run_job(j, 1, 0, "reload");
      run_job(j, 0, 0, "after-reload");
      rresp_lo = j.w_base + 32 * (j.beats / 2);
      rresp_hi = j.w_base + 32 * j.beats;
      inj_rresp = 1;
      run_job(j, 0, 0, "rresp-w", 6'b001000);
      if (inj_rresp) fail("weight SLVERR not injected");
      run_job(j, 0, 0, "after-rresp-w");
      rresp_lo = j.act_base;
      rresp_hi = j.act_base + 32 * 8 * j.nb;
      inj_rresp = 1;
      run_job(j, 1, 0, "rresp-act2", 6'b001000);
      if (inj_rresp) fail("activation SLVERR not injected");
      axil_write(A_CTRL, 32'h4);
      axil_read(A_STATUS, st);
      if (st[7:1] != 0) fail($sformatf("CLEAR left STATUS %08x", st));
      run_job(j, 0, 0, "after-clear");
      inj_bresp = 1;
      run_job(j, 0, 1, "bresp-last", 6'b001000);
      if (inj_bresp) fail("final BRESP SLVERR not injected");
      run_job(j, 0, 1, "after-bresp");
    end

    // Results at the top of the address space: 256 groups (an even count, 4 KiB of results) at RES_BASE
    // 0x7FFFF000 end exactly at 2 GiB and must be accepted; 257 groups must be refused. The weight stream is the
    // 'edge' job repeated 64 times, so the result rows repeat with it.
    begin
      job_t j;
      int e;
      logic [255:0] keep[$];
      e = -1;
      foreach (jobs[i]) if (jobs[i].name == "edge") e = i;
      if (e < 0) $fatal(1, "jobs.txt has no 'edge' job");
      j = jobs[e];
      j.reps = 256 / j.groups;
      j.groups = 256;
      j.beats = jobs[e].beats * j.reps;
      j.w_base = 64'h0200_0000;
      j.res_base = 64'h7FFF_F000;
      for (int c = 0; c < j.reps; c++)
        for (int i = 0; i < jobs[e].beats; i++) mem[j.w_base / 32 + c * jobs[e].beats + i] = mem_rd(jobs[e].w_base / 32 + i);
      // the last vector job's weights reach into this page
      for (int b = 0; b < 128; b++) keep.push_back(mem_rd(j.res_base / 32 + b));
      run_job(j, 1, 0, "top");
      bad_cfg(j, "257 groups at the top", j.w_base, (j.beats + jobs[e].beats / jobs[e].groups) * 32, j.nb, 257,
              j.act_base, j.res_base, 0);
      for (int b = 0; b < 128; b++) mem[j.res_base / 32 + b] = keep[b];
    end

    // K-scaled region checks (docs/m2-kcolumn.md). A K = 4 result region of 64 groups (4 KiB) ending exactly
    // at 2 GiB is accepted and compared (the weight stream is k5120x4 repeated, so its results repeat); 65
    // groups are refused. K = 3: 86 groups (4,128 bytes) at the top are refused, and so is the same region
    // reaching into weights 4 KiB above it (both fit at K = 1). An activation whose K-th blob (and only that
    // one) crosses RES_BASE, or 2 GiB, is refused. The +16 rounding for odd groups at odd K cannot change a
    // check outcome (every boundary is at least 32-byte aligned), so it has no refusal case of its own.
    begin
      job_t j4, j3, j2;
      int e;
      logic [255:0] keep[$];
      e = job_idx("k5120x4");
      j4 = jobs[e];
      if (64 % j4.groups != 0) $fatal(1, "k5120x4 groups must divide 64 (has %0d)", j4.groups);
      j4.reps = 64 / j4.groups;
      j4.groups = 64;
      j4.beats = jobs[e].beats * j4.reps;
      j4.w_base = 64'h0300_0000;
      j4.res_base = 64'h7FFF_F000;
      for (int c = 0; c < j4.reps; c++)
        for (int i = 0; i < jobs[e].beats; i++)
          mem[j4.w_base / 32 + c * jobs[e].beats + i] = mem_rd(jobs[e].w_base / 32 + i);
      for (int b = 0; b < 128; b++) keep.push_back(mem_rd(j4.res_base / 32 + b));
      run_job(j4, 1, 0, "res-top-k4");
      bad_cfg(j4, "K=4 result beyond 2 GiB", j4.w_base, (j4.beats + jobs[e].beats / jobs[e].groups) * 32, j4.nb,
              65, j4.act_base, j4.res_base, 0, -1, 4);
      for (int b = 0; b < 128; b++) mem[j4.res_base / 32 + b] = keep[b];

      j3 = jobs[job_idx("k1024x3")];
      bad_cfg(j3, "K=3 result beyond 2 GiB (86 groups)", 64'h0100_0000, 86 * j3.nb * 544, j3.nb, 86, j3.act_base,
              32'h7FFF_F000, 1, -1, 3);
      bad_cfg(j3, "K=3 result reaches the weights", 64'h7F00_1000, 86 * j3.nb * 544, j3.nb, 86, j3.act_base,
              32'h7F00_0000, 1, -1, 3);
      // K-1 blobs end 32 bytes before RES_BASE, the K-th crosses it
      bad_cfg(j3, "K=3 activation's 3rd blob crosses RES_BASE", 64'h0100_0000, j3.groups * j3.nb * 544, j3.nb,
              j3.groups, 32'(64'h7FFF_F000 - 2 * blob_bytes(j3.nb) - 32), 32'h7FFF_F000, 1, j3.nb, 3);
      j2 = jobs[job_idx("k32768x4")];
      bad_cfg(j2, "K=4 LOAD_ACT 4th blob beyond 2 GiB", 64'h0100_0000, j2.nb * 544, j2.nb, 1,
              32'(64'h8000_0000 - 3 * blob_bytes(j2.nb) - 32), 32'h7F00_0000, 1, j2.nb, 4);
    end

    // ================= descriptor queue (docs/m3-pipelined-engine.md) =================
    begin
      int vj[$];
      int slot;
      longint cyc_q, cyc_one, cyc_sum;
      logic [31:0] v, st;
      job_t a, b;
      axil_read(A_Q_PARAMS, v);
      $display("  Q_PARAMS %08x (QDEPTH=%0d, descriptor v%0d)", v, v[15:0], v[23:16]);
      if (v[15:0] != 16'(QDEPTH) || v[23:16] != 8'd1) fail($sformatf("Q_PARAMS %08x", v));
      axil_write(A_CTRL, 32'h4);
      foreach (jobs[i]) if (jobs[i].name.substr(0, 2) != "ovf") vj.push_back(i);

      // Q1: every vector shape and K back to back. Loads alternate the halves and each half's resident rerun
      // follows the other half's load, so a copy into one half overlaps the dot core on the other, and a copy
      // into the half the core still reads must wait.
      slot = 0;
      for (int i = 0; i < vj.size(); i += 2) begin
        int i2;
        i2 = (i + 1 < vj.size()) ? i + 1 : 0;
        a = jobs[vj[i]];
        b = jobs[vj[i2]];
        a.res_base = QRES_BASE + 4096 * slot++;
        qadd(a, 1, 0);
        b.res_base = QRES_BASE + 4096 * slot++;
        qadd(b, 1, 1);
        a.res_base = QRES_BASE + 4096 * slot++;
        qadd(a, 0, 0);
        b.res_base = QRES_BASE + 4096 * slot++;
        qadd(b, 0, 1);
      end
      // K below the loaded columns on a resident half (k5120x4 loaded with K = 4 into half 1)
      a = jobs[job_idx("k5120x4")];
      a.res_base = QRES_BASE + 4096 * slot++;
      qadd(a, 1, 1);
      for (int k = 1; k <= 4; k++) begin
        a.res_base = QRES_BASE + 4096 * slot++;
        qadd(a, 0, 1, k);
      end
      run_queue("mixed", cyc_q);

      // Q2: errors mid-queue. A refused descriptor (NB = 0), a refused resident K, SLVERR on one job's
      // weights and a NaN activation scale each mark only their own record; every other job is exact.
      begin
        job_t j1, j2, j3, jn;
        logic [255:0] d;
        longint nan_act;
        j1 = jobs[job_idx("k4096")];
        j2 = jobs[job_idx("k5120")];
        j3 = jobs[job_idx("k16384")];
        qclear();
        slot = 0;
        j1.res_base = QRES_BASE + 4096 * slot++;
        qadd(j1, 1, 0);
        j1.res_base = QRES_BASE + 4096 * slot++;
        qadd(j1, 1, 0, 0, 6'b010000);
        q_rawon[$] = 1;
        d = mk_desc(j1, 1, 0, 1, 0);
        d[135:128] = 8'd0;                     // NB = 0
        q_raw[$] = d;
        j1.res_base = QRES_BASE + 4096 * slot++;
        qadd(j1, 0, 0);
        j2.res_base = QRES_BASE + 4096 * slot++;
        qadd(j2, 1, 1, 0, 6'b001000);
        j2.res_base = QRES_BASE + 4096 * slot++;
        qadd(j2, 0, 1, 0, 6'b010000);
        q_rawon[$] = 1;
        q_raw[$] = mk_desc(j2, 0, 1, 4, 0);  // K = 4 on a half loaded with one column
        j3.res_base = QRES_BASE + 4096 * slot++;
        qadd(j3, 1, 0);
        // j1 with a NaN in a copy of its activation
        nan_act = 64'h7E80_0000;
        for (int w = 0; w < blob_bytes(j1.nb) / 32; w++) mem[nan_act / 32 + w] = mem_rd(j1.act_base / 32 + w);
        begin
          logic [255:0] sbeat;
          sbeat = mem_rd(nan_act / 32 + 8 * j1.nb);
          sbeat[31:0] = 32'h7fc0_0000;
          mem[nan_act / 32 + 8 * j1.nb] = sbeat;
        end
        jn = j1;
        jn.act_base = nan_act;
        jn.res_base = QRES_BASE + 4096 * slot++;
        qadd(jn, 1, 1, 0, 6'b000001, 0);
        j1.res_base = QRES_BASE + 4096 * slot++;
        qadd(j1, 1, 0);
        j2.res_base = QRES_BASE + 4096 * slot++;
        qadd(j2, 1, 1);
        rresp_lo = j2.w_base + 32 * (j2.beats / 2);
        rresp_hi = j2.w_base + 32 * j2.beats;
        inj_rresp = 1;
        run_queue("errors", cyc_q);
        if (inj_rresp) fail("queue weight SLVERR not injected");
        axil_read(A_Q_ERRS, v);
        if (v[7:2] != 6'b011001) fail($sformatf("Q_ERRS %08x, expected cfg|axi|special", v));
        // CLEAR (idle) clears the batch status
        axil_write(A_CTRL, 32'h4);
        axil_read(A_Q_STATUS, st);
        if (st != 0) fail($sformatf("Q_STATUS %08x after CLEAR", st));
      end

      // Q3: many small resident jobs on one activation (the MoE gate/up pattern), with the write channel held
      // for a while mid-batch: results back up into the result FIFO, the dot core and the weight stream stall,
      // and the batch resumes exactly.
      begin
        job_t jr;
        jr = jobs[job_idx("rand")];
        qclear();
        slot = 0;
        jr.res_base = QRES_BASE + 4096 * slot++;
        qadd(jr, 1, 0);
        for (int i = 0; i < 40; i++) begin
          jr.res_base = QRES_BASE + 4096 * slot++;
          qadd(jr, 0, 0);
        end
        fork
          run_queue("backpressure", cyc_q);
          begin
            repeat (6000) @(posedge clk);
            hold_aw = 1;
            repeat (5000) @(posedge clk);
            hold_aw = 0;
          end
        join
      end

      // Q4: refused queue configurations and a failed descriptor fetch
      bad_queue(DESC_BASE, 0, "Q_COUNT = 0");
      bad_queue(DESC_BASE, QDEPTH + 1, "Q_COUNT above QDEPTH");
      bad_queue(DESC_BASE + 16, 1, "Q_BASE not 32-byte aligned");
      bad_queue(64'h8000_0000 - 32 * 4, 5, "descriptors beyond 2 GiB");
      begin
        longint ar0, aw0;
        job_t j1;
        j1 = jobs[job_idx("k4096")];
        for (int i = 0; i < 3; i++) begin
          j1.res_base = QRES_BASE + 4096 * i;
          mem[DESC_BASE / 32 + i] = mk_desc(j1, 1, 0, 1, seq + i);
        end
        rresp_lo = DESC_BASE + 32;
        rresp_hi = DESC_BASE + 64;
        inj_rresp = 1;
        ar0 = ar_count;
        aw0 = aw_count;
        axil_write(A_Q_BASE, DESC_BASE[31:0]);
        axil_write(A_Q_COUNT, 32'd3);
        axil_write(A_Q_CTRL, 32'h1);
        do axil_read(A_Q_STATUS, st); while (!st[1]);
        if (!st[3] || st[31:16] != 0) fail($sformatf("descriptor SLVERR: Q_STATUS %08x", st));
        if (inj_rresp) fail("descriptor SLVERR not injected");
        repeat (50) @(posedge clk);
        if (ar_count != ar0 + 1 || aw_count != aw0)
          fail($sformatf("descriptor SLVERR: %0d ARs %0d AWs (expected the fetch only)", ar_count - ar0, aw_count - aw0));
        $display("  refused queue: SLVERR on a descriptor beat (no job ran)");
      end

      // Q5: the CSR path and the queue exclude each other while busy; the CSR path works after a queue
      begin
        job_t j3;
        j3 = jobs[job_idx("k16384")];
        qclear();
        for (int i = 0; i < 4; i++) begin
          j3.res_base = QRES_BASE + 4096 * i;
          qadd(j3, i == 0, 0);
        end
        queue_start();
        axil_write(A_JOB_SEQ, 32'd9999);
        axil_write(A_CTRL, 32'h1);             // ignored: a queue runs
        queue_finish("csr-excl", cyc_q);
        run_job(jobs[1], 1, 0, "after-queue");
        // Q_CTRL.START while a CSR job runs is ignored
        axil_write(A_JOB_SEQ, 32'(seq));
        axil_write(A_CTRL, 32'h3);
        axil_write(A_Q_COUNT, 32'd2);
        axil_write(A_Q_CTRL, 32'h1);
        wait_done(st);
        if (st[31:16] != 16'(seq)) fail($sformatf("CSR job seq %0d after Q_START while busy", st[31:16]));
        axil_read(A_Q_STATUS, st);
        if (st[31:16] != 16'd1 || st[3]) fail($sformatf("Q_START during a CSR job changed Q_STATUS %08x", st));
        repeat (200) @(posedge clk);
        axil_read(A_STATUS, st);
        if (st[0]) fail("a queue started after Q_START while busy");
        seq++;
      end

      // Q6: engine time, 16 jobs one at a time (CSR) against one queue of the same 16
      begin
        job_t j3;
        logic [31:0] ct;
        j3 = jobs[job_idx("k16384")];
        cyc_sum = 0;
        for (int i = 0; i < 16; i++) begin
          run_job(j3, i == 0, 0, "single");
          axil_read(A_CYC_TOTAL, ct);
          cyc_sum += ct;
        end
        qclear();
        for (int i = 0; i < 16; i++) begin
          j3.res_base = QRES_BASE + 4096 * i;
          qadd(j3, 0, 0);
        end
        run_queue("overlap", cyc_q);
        $display("  queue overlap: 16 x k16384 engine cycles one at a time %0d, queued %0d (%.1f%%)", cyc_sum, cyc_q,
                 100.0 * real'(cyc_q) / real'(cyc_sum));
        if (cyc_q >= cyc_sum) fail("queued jobs not faster than one at a time");
      end

      // Q7: a full queue (QDEPTH jobs) of small jobs on one resident activation
      begin
        job_t je;
        je = jobs[job_idx("edge")];
        qclear();
        for (int i = 0; i < QDEPTH; i++) begin
          job_t j;
          j = je;   // every job reads the one resident activation, so all share the vector job
          j.res_base = QRES_BASE + 4096 * i;
          qadd(j, i == 0, 1);
        end
        run_queue("full-depth", cyc_q);
      end

      // Q8: Q_CTRL.START while a queue runs is ignored. Batch A keeps running and its records are intact; the
      // second batch (own descriptors, own result slots outside every allowed write region) never runs.
      begin
        job_t j3, jb;
        longint d2, ar0;
        logic [31:0] st2;
        d2 = DESC_BASE + 64'h0001_0000;
        qclear();
        j3 = jobs[job_idx("k16384")];
        for (int i = 0; i < 6; i++) begin
          j3.res_base = QRES_BASE + 4096 * i;
          qadd(j3, i == 0, 0);
        end
        jb = jobs[job_idx("k4096")];
        for (int i = 0; i < 3; i++) begin
          jb.res_base = QRES_BASE + 4096 * (64 + i);
          mem[d2 / 32 + i] = mk_desc(jb, 1, 1, 1, 5000 + i);
          for (int b = 0; b < 8; b++) mem[jb.res_base / 32 + b] = {8{32'h5a5a_5a5a}};
        end
        queue_start();
        axil_write(A_Q_BASE, d2[31:0]);
        axil_write(A_Q_COUNT, 32'd3);
        axil_write(A_Q_CTRL, 32'h1);
        axil_read(A_Q_STATUS, st2);
        if (!st2[0] || st2[1]) fail($sformatf("Q8: batch A not running at the second START (Q_STATUS %08x)", st2));
        queue_finish("start-busy", cyc_q);
        ar0 = ar_count;
        repeat (300) @(posedge clk);
        axil_read(A_Q_STATUS, st2);
        if (st2[0] || !st2[1] || st2[31:16] != 16'd6)
          fail($sformatf("Q8: Q_STATUS %08x after batch A (a second batch ran?)", st2));
        if (ar_count != ar0) fail("Q8: reads after batch A ended");
        for (int i = 0; i < 3; i++)
          for (int b = 0; b < 8; b++)
            if (mem_rd((QRES_BASE + 4096 * (64 + i)) / 32 + b) !== {8{32'h5a5a_5a5a}})
              fail($sformatf("Q8: the refused batch wrote result slot %0d", i));
      end

      // Q9: back-to-back batches without CLEAR, a shorter one after a longer one. The second START clears
      // DONE and the record count at once; records past its count still hold the first batch's (stale) entries,
      // which the host tells apart by Q_STATUS [31:16].
      begin
        job_t j1, j2;
        int s_long;
        logic [31:0] st2, rv;
        j1 = jobs[job_idx("k4096")];
        j2 = jobs[job_idx("k5120")];
        qclear();
        for (int i = 0; i < 8; i++) begin
          j1.res_base = QRES_BASE + 4096 * i;
          qadd(j1, i == 0, 0);
        end
        s_long = seq;
        run_queue("long", cyc_q);
        qclear();
        for (int i = 0; i < 3; i++) begin
          j2.res_base = QRES_BASE + 4096 * (16 + i);
          qadd(j2, i == 0, 1);
        end
        queue_start();
        axil_read(A_Q_STATUS, st2);
        if (!st2[0] || st2[1] || st2[31:16] >= 16'd3)
          fail($sformatf("Q9: Q_STATUS %08x right after the second START (stale DONE or count)", st2));
        queue_finish("short", cyc_q);
        for (int i = 3; i < 8; i++) begin
          axil_read(A_Q_REC + 13'(4 * i), rv);
          if (rv[31:16] != 16'(s_long + i)) fail($sformatf("Q9: stale record %0d changed (%08x)", i, rv));
        end
      end

      // Q10: a stray R and a stray B in the middle of a batch: every record is clean (strays belong to no job),
      // Q_STATUS.ERR and Q_ERRS [7] show them, and so does STATUS [7]. The next START clears the batch's stray
      // bit but not STATUS [7]; CLEAR clears both.
      begin
        job_t j3;
        j3 = jobs[job_idx("k16384")];
        qclear();
        for (int i = 0; i < 8; i++) begin
          j3.res_base = QRES_BASE + 4096 * i;
          qadd(j3, i == 0, 0);
        end
        q_stray_exp = 1;
        st_stray_exp = 1;
        fork
          run_queue("stray", cyc_q);
          begin
            wait_records(1);
            hold_ar = 1;
            while (arq.size() != 0) @(posedge clk);
            repeat (5) @(posedge clk);
            if (!dut.busy) fail("Q10: batch ended before the stray R");
            inj_r = 1;
            wait (!inj_r && !stray_r_out);
            repeat (5) @(posedge clk);
            hold_ar = 0;
            while (dut.n_done < 3) @(posedge clk);
            hold_aw = 1;
            while (bq.size() != 0 || awq.size() != 0) @(posedge clk);
            repeat (5) @(posedge clk);
            if (!dut.busy) fail("Q10: batch ended before the stray B");
            inj_b = 1;
            wait (!inj_b && !stray_b_out);
            repeat (5) @(posedge clk);
            hold_aw = 0;
          end
        join
        // next batch without CLEAR: its own Q_STATUS has no stray, STATUS [7] stays
        qclear();
        for (int i = 0; i < 2; i++) begin
          j3.res_base = QRES_BASE + 4096 * (8 + i);
          qadd(j3, 0, 0);
        end
        q_stray_exp = 0;
        run_queue("after-stray", cyc_q);
        st_stray_exp = 0;
        axil_write(A_CTRL, 32'h4);
        axil_read(A_STATUS, st);
        if (st[7:1] != 0) fail($sformatf("Q10: CLEAR left STATUS %08x", st));
      end

      // Q11: SLVERR on a LOAD's activation copy poisons that half: the LOAD's record and every later resident job
      // on the half report ERR_AXI, the other half is unaffected, a clean LOAD clears the poison. The poison
      // outlives the batch; an idle CLEAR clears it.
      begin
        job_t j1, j2;
        j1 = jobs[job_idx("k4096")];
        j2 = jobs[job_idx("k5120")];
        qclear();
        slot = 0;
        j1.res_base = QRES_BASE + 4096 * slot++;
        qadd(j1, 1, 0, 0, 6'b001000);
        for (int i = 0; i < 3; i++) begin
          j1.res_base = QRES_BASE + 4096 * slot++;
          qadd(j1, 0, 0, 0, 6'b001000);
        end
        j2.res_base = QRES_BASE + 4096 * slot++;
        qadd(j2, 1, 1);
        j2.res_base = QRES_BASE + 4096 * slot++;
        qadd(j2, 0, 1);
        j1.res_base = QRES_BASE + 4096 * slot++;
        qadd(j1, 1, 0);
        j1.res_base = QRES_BASE + 4096 * slot++;
        qadd(j1, 0, 0);
        rresp_lo = j1.act_base;
        rresp_hi = j1.act_base + 32 * 8 * j1.nb;
        inj_rresp = 1;
        run_queue("act-poison", cyc_q);
        if (inj_rresp) fail("Q11: activation SLVERR not injected");
        // a failed load ends the batch; the next batch's resident jobs on that half are still flagged
        qclear();
        j1.res_base = QRES_BASE;
        qadd(j1, 1, 0, 0, 6'b001000);
        inj_rresp = 1;
        run_queue("poison-last", cyc_q);
        if (inj_rresp) fail("Q11: activation SLVERR not injected (2)");
        qclear();
        j1.res_base = QRES_BASE + 4096;
        qadd(j1, 0, 0, 0, 6'b001000);
        j2.res_base = QRES_BASE + 8192;
        qadd(j2, 0, 1);
        run_queue("poison-next", cyc_q);
        axil_write(A_CTRL, 32'h4);
        qclear();
        j1.res_base = QRES_BASE;
        qadd(j1, 0, 0);
        run_queue("poison-cleared", cyc_q);
      end

      // Q12: per-record attribution of write and read-protocol errors. BRESP SLVERR on one entry's last burst,
      // RLAST flipped on one entry's weights (ERR_INTERNAL, its half not poisoned) and on another entry's
      // activation copy (ERR_INTERNAL, and the resident job after it gets ERR_AXI); every neighbour is clean.
      begin
        job_t j1, j2, j3, j4;
        int nbe;
        j1 = jobs[job_idx("k4096")];
        j2 = jobs[job_idx("k5120")];
        j3 = jobs[job_idx("k16384")];
        j4 = jobs[job_idx("k256x4")];
        qclear();
        slot = 0;
        j1.res_base = QRES_BASE + 4096 * slot++;
        qadd(j1, 1, 0);
        j2.res_base = QRES_BASE + 4096 * slot++;
        qadd(j2, 1, 1);
        j1.res_base = QRES_BASE + 4096 * slot++;
        qadd(j1, 0, 0, 0, 6'b001000);                      // 2: BRESP SLVERR
        nbe = (j1.groups * R + 7) / 8;
        bresp_at = j1.res_base + 32 * nbe;
        j2.res_base = QRES_BASE + 4096 * slot++;
        qadd(j2, 0, 1);
        j3.res_base = QRES_BASE + 4096 * slot++;
        qadd(j3, 1, 0, 0, 6'b000100);                      // 4: RLAST flipped on its weights
        flip_lo[0] = j3.w_base + 32 * (j3.beats / 2);
        flip_hi[0] = j3.w_base + 32 * j3.beats;
        j3.res_base = QRES_BASE + 4096 * slot++;
        qadd(j3, 0, 0);                                    // 5: same half, clean
        j4.res_base = QRES_BASE + 4096 * slot++;
        qadd(j4, 1, 1, 0, 6'b000100);                      // 6: RLAST flipped on its activation copy
        flip_lo[1] = j4.act_base;
        flip_hi[1] = j4.act_base + 32 * 8 * j4.nb;
        j4.res_base = QRES_BASE + 4096 * slot++;
        qadd(j4, 0, 1, 0, 6'b001000);                      // 7: poisoned half
        j1.res_base = QRES_BASE + 4096 * slot++;
        qadd(j1, 1, 0);
        inj_bresp = 1;
        inj_flip[0] = 1;
        inj_flip[1] = 1;
        run_queue("attribution", cyc_q);
        if (inj_bresp || inj_flip[0] || inj_flip[1])
          fail($sformatf("Q12: injection missing (bresp %0d flip %0d %0d)", inj_bresp, inj_flip[0], inj_flip[1]));
        inj_bresp = 0;
        bresp_at = -1;
        // reload half 1 so the later tests start clean
        qclear();
        j2.res_base = QRES_BASE;
        qadd(j2, 1, 1);
        run_queue("unpoison", cyc_q);
      end

      // Q13: descriptors with reserved bits set (w4 [31:26], w5 [31:16]) are refused with ERR_CFG and no reads
      begin
        job_t j1;
        logic [255:0] d;
        int rb[4] = '{154, 159, 176, 191};
        j1 = jobs[job_idx("k4096")];
        qclear();
        slot = 0;
        j1.res_base = QRES_BASE + 4096 * slot++;
        qadd(j1, 1, 0);
        foreach (rb[i]) begin
          j1.res_base = QRES_BASE + 4096 * slot++;
          qadd(j1, i == 0, 0, 0, 6'b010000);
          q_rawon[$] = 1;
          d = mk_desc(j1, i == 0, 0, 1, 0);
          d[rb[i]] = 1'b1;
          q_raw[$] = d;
        end
        j1.res_base = QRES_BASE + 4096 * slot++;
        qadd(j1, 0, 0);
        run_queue("reserved", cyc_q);
      end

      // Q14: CTRL.CLEAR (0x4, and 0x5 = CLEAR with START) while a batch runs changes nothing: records, the record
      // count, the batch errors and K survive, and no CSR job starts. CLEAR once idle then clears.
      begin
        job_t j3;
        logic [31:0] st2, kv;
        j3 = jobs[job_idx("k16384")];
        axil_write(A_K, 32'd3);
        qclear();
        j3.res_base = QRES_BASE;
        qadd(j3, 1, 0);
        j3.res_base = QRES_BASE + 4096;
        qadd(j3, 0, 0, 0, 6'b010000);
        q_rawon[$] = 1;
        q_raw[$] = mk_desc(j3, 0, 0, 0, 0);               // K = 0: refused
        for (int i = 2; i < 8; i++) begin
          j3.res_base = QRES_BASE + 4096 * i;
          qadd(j3, 0, 0);
        end
        queue_start();
        wait_records(2);
        axil_write(A_CTRL, 32'h4);
        axil_write(A_CTRL, 32'h5);
        axil_read(A_Q_STATUS, st2);
        if (!st2[0] || st2[1] || st2[31:16] < 16'd2 || !st2[2])
          fail($sformatf("Q14: Q_STATUS %08x after CLEAR while busy", st2));
        queue_finish("clear-busy", cyc_q);
        axil_read(A_K, kv);
        if (kv != 32'd3) fail($sformatf("Q14: K %0d after CLEAR while busy (expected 3)", kv));
        axil_write(A_CTRL, 32'h4);
        axil_read(A_Q_STATUS, st2);
        if (st2 != 0) fail($sformatf("Q14: Q_STATUS %08x after an idle CLEAR", st2));
        axil_read(A_K, kv);
        if (kv != 32'd1) fail($sformatf("Q14: K %0d after an idle CLEAR", kv));
      end

      // Q15: the C_ACTWAIT interlock. A long resident job on a half, with the write channel held so its results
      // back up and the dot core stalls, then a LOAD of a different activation into the same half: the copy must
      // wait for the core (the bench assertion above checks every act_buf write), and both jobs are exact.
      // Repeated for the largest region (K = 4, NB = 128) and the smallest (NB = 1), where the core's last reads
      // are the copy's first addresses.
      begin
        job_t je, big, jt, a4, b4, s1, s4;
        je = jobs[job_idx("edge")];
        big = je;                                  // 'edge' repeated to 256 groups: 1,024 results, one 4 KiB slot
        big.reps = 256 / je.groups;
        big.groups = 256;
        big.beats = je.beats * big.reps;
        big.w_base = 64'h0200_0000;
        for (int c = 0; c < big.reps; c++)
          for (int i = 0; i < je.beats; i++) mem[big.w_base / 32 + c * je.beats + i] = mem_rd(je.w_base / 32 + i);
        jobs.push_back(big);                       // named 'edge' for its vector files; addressed by index
        jt = jobs[job_idx("tiny")];
        if (jt.nb != je.nb) $fatal(1, "Q15 needs 'tiny' and 'edge' with the same NB");
        a4 = jobs[job_idx("k32768x4")];
        b4 = jobs[job_idx("k5120x4")];
        s1 = jobs[job_idx("k256")];
        s4 = jobs[job_idx("k256x4")];
        qclear();
        slot = 0;
        je.res_base = QRES_BASE + 4096 * slot++;
        qadd(je, 1, 1);
        big.res_base = QRES_BASE + 4096 * slot;  // fills its slot: leave the next one free for the overrun check
        slot += 2;
        qadd(big, 0, 1);
        q_ji[$] = jobs.size() - 1;
        jt.res_base = QRES_BASE + 4096 * slot++;
        qadd(jt, 1, 1);
        jt.res_base = QRES_BASE + 4096 * slot++;
        qadd(jt, 0, 1);
        a4.res_base = QRES_BASE + 4096 * slot++;
        qadd(a4, 1, 0);
        a4.res_base = QRES_BASE + 4096 * slot++;
        qadd(a4, 0, 0);
        b4.res_base = QRES_BASE + 4096 * slot++;
        qadd(b4, 1, 0);
        b4.res_base = QRES_BASE + 4096 * slot++;
        qadd(b4, 0, 0);
        s1.res_base = QRES_BASE + 4096 * slot++;
        qadd(s1, 1, 1);
        s1.res_base = QRES_BASE + 4096 * slot++;
        qadd(s1, 0, 1);
        s4.res_base = QRES_BASE + 4096 * slot++;
        qadd(s4, 1, 1);
        s4.res_base = QRES_BASE + 4096 * slot++;
        qadd(s4, 0, 1);
        fork
          run_queue("actwait", cyc_q);
          begin
            wait_records(1);
            hold_aw = 1;
            repeat (9000) @(posedge clk);
            if (!dut.d_busy || dut.u_dot.sel_q != 1'b1) fail("Q15: the long job was not running under the AW hold");
            hold_aw = 0;
          end
        join
        jobs.delete(jobs.size() - 1);
      end
    end

    begin
      logic [31:0] lo, hi, lo2, hi2;
      axil_read(A_FREE_LO, lo);
      axil_read(A_FREE_HI, hi);
      axil_read(A_FREE_LO, lo2);
      axil_read(A_FREE_HI, hi2);
      if ({hi2, lo2} <= {hi, lo}) fail("FREE counter not increasing");
    end

    // M4 diagnostic counters: verify default (tap absent) and synthetic MIG tap stimulation during a real job.
    begin
      logic [31:0] mst, olo, ohi, rgc, rgn, rgm, rlow, cacc, ast, shs, sid;
      logic [31:0] mrgc, mrgn, mrgm, refc, perc, actc, prec, paw, cstl, hstl, bg0, bg1, txf, csf;
      logic [31:0] f0, f1, f2, f3, molo, mohi, momax, cycw;
      bit drive_tap;
      int tap_phase;
      axil_read(A_MIG_STATUS, mst);
      if (mst != 32'h0000_0000) fail($sformatf("MIG_STATUS without tap: %08x", mst));
      drive_tap = 1;
      tap_phase = 0;
      fork
        run_job(jobs[job_idx("edge")], 1, 0, "m4-tap");
        begin
          while (drive_tap) begin
            @(negedge clk);
            tap_phase++;
            mig_dbg = '0;
            mig_dbg[39:32] = 8'hA5;
            mig_dbg[0]     = 1'b1;
            mig_dbg[1]     = (tap_phase % 4 != 3);                  // app_en
            mig_dbg[2]     = (tap_phase % 5 != 0);                  // app_rdy
            mig_dbg[3]     = 1'b1;                                  // cmd is read
            mig_dbg[4]     = mig_dbg[1] && mig_dbg[2];              // app_rd_accepted
            mig_dbg[5]     = (tap_phase > 8) && (tap_phase % 2 == 0); // app_rdv (50% < 60% acc, so outst > 0)
            mig_dbg[6]     = 1'b0;
            mig_dbg[7]     = (tap_phase % 3 == 0);
            mig_dbg[8 + (tap_phase & 3)] = mig_dbg[4];              // fsm 0..3 accept
            mig_dbg[12]    = (tap_phase % 7 == 0);                  // txn_fifo_full
            mig_dbg[13]    = (tap_phase % 11 == 0);                 // cas_fifo_full
            mig_dbg[14]    = (tap_phase % 13 == 0);                 // refReq
            mig_dbg[15]    = (tap_phase % 17 == 0);                 // periodic
            mig_dbg[16]    = (tap_phase % 2 == 0);                  // rdCAS
            mig_dbg[17]    = (tap_phase % 9 == 0);                  // cas_stall
            mig_dbg[18]    = (tap_phase % 19 == 0);                 // winAct
            mig_dbg[19]    = (tap_phase % 23 == 0);                 // preIss
            mig_dbg[20]    = tap_phase[1];                          // BG0 vs BG1 on rdCAS
            mig_dbg[21]    = (tap_phase % 6 == 0);                  // actReq
            mig_dbg[23]    = (tap_phase % 8 == 0);                  // hol_stall
          end
        end
      join_any
      drive_tap = 0;
      wait fork;
      axil_read(A_MIG_STATUS, mst);
      if (mst != 32'h0000_A501) fail($sformatf("MIG_STATUS with tap: %08x", mst));
      mig_dbg = '0;
      repeat (4) @(posedge clk);
      axil_read(A_CYC_W, cycw);
      axil_read(A_OUTST_SUM_LO, olo);
      axil_read(A_OUTST_SUM_HI, ohi);
      axil_read(A_R_GAP_CYC, rgc);
      axil_read(A_R_GAP_CNT, rgn);
      axil_read(A_R_GAP_MAX, rgm);
      axil_read(A_MIG_RDY_LOW, rlow);
      axil_read(A_MIG_CMD_ACC, cacc);
      axil_read(A_MIG_APP_STALL, ast);
      axil_read(A_MIG_SHIM_STARVE, shs);
      axil_read(A_MIG_SAXI_IDLE, sid);
      axil_read(A_MIG_RDV_GAP_CYC, mrgc);
      axil_read(A_MIG_RDV_GAP_CNT, mrgn);
      axil_read(A_MIG_RDV_GAP_MAX, mrgm);
      axil_read(A_MIG_REF_CYC, refc);
      axil_read(A_MIG_PER_CYC, perc);
      axil_read(A_MIG_ACT_CNT, actc);
      axil_read(A_MIG_PRE_CNT, prec);
      axil_read(A_MIG_PRE_ACT_WAIT, paw);
      axil_read(A_MIG_CAS_STALL, cstl);
      axil_read(A_MIG_HOL_STALL, hstl);
      axil_read(A_MIG_BG0_CAS, bg0);
      axil_read(A_MIG_BG1_CAS, bg1);
      axil_read(A_MIG_TXN_FULL, txf);
      axil_read(A_MIG_CAS_FULL, csf);
      axil_read(A_MIG_FSM0_ACC, f0);
      axil_read(A_MIG_FSM1_ACC, f1);
      axil_read(A_MIG_FSM2_ACC, f2);
      axil_read(A_MIG_FSM3_ACC, f3);
      axil_read(A_MIG_OUTST_SUM_LO, molo);
      axil_read(A_MIG_OUTST_SUM_HI, mohi);
      axil_read(A_MIG_OUTST_MAX, momax);
      if ({ohi, olo} == 64'd0) fail("OUTST_SUM zero");
      if (rgap > 0 && (rgc == 0 || rgn == 0 || rgm == 0))
        fail($sformatf("R_GAP counters zero under rgap=%0d: cyc=%0d cnt=%0d max=%0d", rgap, rgc, rgn, rgm));
      if (rlow == 0 || cacc == 0 || ast == 0 || shs == 0 || sid == 0)
        fail($sformatf("MIG UI counters zero: rlow=%0d acc=%0d ast=%0d shs=%0d sid=%0d", rlow, cacc, ast, shs, sid));
      if (rlow + cacc + shs + sid != cycw)
        fail($sformatf("MIG UI cycle partition %0d != CYC_W %0d", rlow + cacc + shs + sid, cycw));
      if (mrgc == 0 || mrgn == 0 || mrgm == 0)
        fail($sformatf("MIG RDV gap counters zero: cyc=%0d cnt=%0d max=%0d", mrgc, mrgn, mrgm));
      if (refc == 0 || perc == 0 || actc == 0 || prec == 0 || paw == 0 || cstl == 0 || hstl == 0)
        fail("MIG MC stall/event counters zero");
      if (bg0 == 0 || bg1 == 0 || txf == 0 || csf == 0)
        fail("MIG BG/FIFO counters zero");
      if (f0 + f1 + f2 + f3 != cacc)
        fail($sformatf("MIG FSM accept sum %0d != CMD_ACC %0d", f0 + f1 + f2 + f3, cacc));
      if ({mohi, molo} == 64'd0 || momax == 0)
        fail("MIG_OUTST counters zero");
      $display("  m4-tap counters ok: cyc_w=%0d outst_mean=%.1f mig_rdy_low=%0d cmd_acc=%0d bg0=%0d bg1=%0d",
               cycw, real'({ohi, olo}) / real'(cycw), rlow, cacc, bg0, bg1);
    end

    $display("SUMMARY jobs=%0d rows=%0d mismatches=%0d errors=%0d ar=%0d r=%0d aw=%0d w=%0d b=%0d partial_strb=%0d",
             jobs_run, total_rows, total_bad, errors, ar_count, r_count, aw_count, w_count, b_count, partial_strb);
    $display("SUMMARY weight beats=%0d cycles=%0d beats/cycle=%.3f stall_ddr=%0d stall_out=%0d", sum_beats,
             sum_cyc_w, real'(sum_beats) / real'(sum_cyc_w), sum_stall_ddr, sum_stall_out);
    // after the first weight beat every cycle is a beat, a DDR stall or an engine stall
    $display("SUMMARY streaming beats/cycle (first to last weight beat) = %.3f",
             real'(sum_beats) / real'(sum_beats + sum_stall_ddr + sum_stall_out));
    if (errors == 0 && total_bad == 0 && jobs_run > 0) $display("PASS (bit-exact vs ggml AVX2 kernel)");
    else $display("FAIL");
    $finish;
  end

  initial begin
    #60_000_000;
    $display("FAIL: timeout");
    $finish;
  end
endmodule
