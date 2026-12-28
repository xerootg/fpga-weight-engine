// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_axi_top: fwe_dot_top with an AXI4 master into DDR4 and an AXI4-Lite register block
// (docs/m1-hw-integration.md, docs/m2-kcolumn.md, docs/m3-pipelined-engine.md). One clock (the MIG ui_clk),
// active-high synchronous reset.
//
// Jobs come from a descriptor queue in block RAM (QDEPTH slots of one 256-bit descriptor each):
//   - CSR path (M1/M2 protocol): START builds one descriptor from the job registers into slot 0 and runs it.
//   - Queue path (M3): Q_CTRL.START fetches Q_COUNT descriptors from DDR4 at Q_BASE into slots 0..Q_COUNT-1
//     (one read command), then runs them back to back. One completion record per job, in job order, in
//     QDEPTH words at byte offset 0x1000; Q_STATUS counts completed jobs so the host polls one register.
//
// Jobs run through three in-order stages, so consecutive jobs overlap:
//   I (issue)   reads the descriptor, checks it (a bad one becomes an ERR_CFG record with no AXI traffic),
//               tracks the resident activation halves and issues the job's read commands (activation, then
//               weights). It runs ahead of C: the next job's reads go out as soon as the reader has issued
//               every AR of the current job, so DDR4 keeps streaming while the current job drains.
//   C (consume) pops the read FIFO in command order: the activation copy (blobs to act_buf), then the weight
//               stream into fwe_dot_top. A copy into an activation half waits until the dot core is not
//               running a job that reads that half; a job's dot start waits until the core finished the
//               previous job (the core pushes its last float into the result FIFO).
//   W (write)   starts the result writer for each started job in order, collects the job's error flags and
//               writes its completion record once its dot job is done and every write response returned.
// Each stage owns one job at a time; small FIFOs (JQ deep) pass jobs between them.
//
// Hazards the engine does not check across jobs: a job must not read (weights or activation) a region that an
// earlier job of the same batch writes. Within a job the checks are the M2 ones (docs/m2-kcolumn.md).
//
// Recovery: there is no abort. The DDR4 software reset (GPIO 1) also resets this block, but not the SmartConnects
// it talks through; it is safe only while the engine is idle. After a real hang, reprogram the FPGA and rescan
// PCIe (docs/m1-hw-integration.md section 4). R or B beats that arrive with nothing outstanding (left over from
// a reset) are dropped and set the sticky ERR_STRAY bit (cleared only by CLEAR); one that arrives while a batch
// runs also sets the batch's stray bit (Q_STATUS.ERR, Q_ERRS [7]), which the next START clears.
//
// Poisoned halves: a LOAD whose activation copy sees an error response or an RLAST error marks its half
// poisoned. Every later job that reads the half without loading it gets ERR_AXI in its record, in this batch and
// in later ones, until a clean LOAD into the half, CTRL.CLEAR while idle, or reset.
module fwe_axi_top #(
    parameter int BURST      = 64,    // read burst, beats
    parameter int RDEPTH     = 512,   // read FIFO, beats
    parameter int FDEPTH     = 512,   // result FIFO in fwe_dot_top
    parameter int WDEPTH     = 32,    // result beat buffer
    parameter int QDEPTH     = 512,   // descriptor queue (job slots); completion records, same count
    parameter int URAM_BYTES = 0      // optional UltraRAM window mapped at 0x8000_0000..0x8000_0000+URAM_BYTES
) (
    input  logic         clk,
    input  logic         rst,
    // AXI4-Lite slave (registers), 13-bit byte address
    input  logic [12:0]  s_axil_awaddr,
    input  logic         s_axil_awvalid,
    output logic         s_axil_awready,
    input  logic [31:0]  s_axil_wdata,
    input  logic [3:0]   s_axil_wstrb,
    input  logic         s_axil_wvalid,
    output logic         s_axil_wready,
    output logic [1:0]   s_axil_bresp,
    output logic         s_axil_bvalid,
    input  logic         s_axil_bready,
    input  logic [12:0]  s_axil_araddr,
    input  logic         s_axil_arvalid,
    output logic         s_axil_arready,
    output logic [31:0]  s_axil_rdata,
    output logic [1:0]   s_axil_rresp,
    output logic         s_axil_rvalid,
    input  logic         s_axil_rready,
    // AXI4 master (DDR4), 256-bit data, single ID
    output logic [31:0]  m_axi_awaddr,
    output logic [7:0]   m_axi_awlen,
    output logic [2:0]   m_axi_awsize,
    output logic [1:0]   m_axi_awburst,
    output logic [3:0]   m_axi_awcache,
    output logic [2:0]   m_axi_awprot,
    output logic         m_axi_awvalid,
    input  logic         m_axi_awready,
    output logic [255:0] m_axi_wdata,
    output logic [31:0]  m_axi_wstrb,
    output logic         m_axi_wlast,
    output logic         m_axi_wvalid,
    input  logic         m_axi_wready,
    input  logic [1:0]   m_axi_bresp,
    input  logic         m_axi_bvalid,
    output logic         m_axi_bready,
    output logic [31:0]  m_axi_araddr,
    output logic [7:0]   m_axi_arlen,
    output logic [2:0]   m_axi_arsize,
    output logic [1:0]   m_axi_arburst,
    output logic [3:0]   m_axi_arcache,
    output logic [2:0]   m_axi_arprot,
    output logic         m_axi_arvalid,
    input  logic         m_axi_arready,
    input  logic [255:0] m_axi_rdata,
    input  logic [1:0]   m_axi_rresp,
    input  logic         m_axi_rlast,
    input  logic         m_axi_rvalid,
    output logic         m_axi_rready,
    // optional MIG UI/MC diagnostic tap from ddr4_0/dbg_bus[39:0] (same ui_clk domain)
    input  logic [39:0]  mig_dbg
);

  localparam int R      = 4;
  localparam int LAT    = 13;
  localparam int NB_MAX = 128;
  localparam int K_MAX  = 4;
  localparam int KW     = $clog2(K_MAX + 1);
  localparam int QAW    = $clog2(QDEPTH);
  localparam int JQ     = 4;               // jobs in flight between stages (I->C and started, not completed)
  localparam int JAW    = $clog2(JQ);
  localparam logic [31:0] ID_VALUE = 32'h4657_4531;  // "FWE1"
  localparam logic [7:0]  DESC_VERSION = 8'd1;

  initial begin
    if (WDEPTH < 16) $fatal(1, "fwe_axi_top: WDEPTH must be >= 16");
    if (QDEPTH < 2 || QDEPTH > 1024 || (QDEPTH & (QDEPTH - 1)) != 0)
      $fatal(1, "fwe_axi_top: QDEPTH must be a power of two, 2..1024 (records sit at 0x1000..0x1FFF)");
  end

  // ---------------- fixed AXI attributes ----------------
  assign m_axi_awsize  = 3'd5;
  assign m_axi_awburst = 2'b01;
  assign m_axi_awcache = 4'b0011;
  assign m_axi_awprot  = 3'b000;
  assign m_axi_arsize  = 3'd5;
  assign m_axi_arburst = 2'b01;
  assign m_axi_arcache = 4'b0011;
  assign m_axi_arprot  = 3'b000;
  assign m_axi_rready  = 1'b1;   // the read credit guarantees FIFO room
  assign m_axi_bready  = 1'b1;

  // ---------------- registers written by the host ----------------
  logic [31:0] r_w_base, r_w_len, r_act_base, r_res_base, r_job_seq, r_scratch, r_q_base, r_q_count;
  logic [7:0]  r_nb, r_act_nb;
  logic [15:0] r_groups;
  logic        r_act_sel;
  logic [KW-1:0] r_k;

  // control pulses from the register block
  logic ctrl_start, ctrl_load, ctrl_clear, ctrl_qstart;

  // ---------------- engine (batch) state ----------------
  logic         busy;            // a batch (one CSR job or a queue) is running
  logic         st_done;         // the batch finished (until the next START or CLEAR)
  logic [QAW:0] n_jobs;          // jobs in the batch, 1..QDEPTH
  logic [QAW:0] n_done;          // completion records written
  logic         q_fetch_err;     // Q_BASE/Q_COUNT refused, or SLVERR on the descriptor fetch: no job ran
  logic [5:0]   q_errs;          // OR of the records' error bits, STATUS [7:2] order: {stray, cfg, axi,
                                 // internal, align, special}; stray: an R/B beat with nothing outstanding
                                 // arrived while the batch ran (global, not in any record)
  logic         q_mode;          // the batch came from Q_CTRL.START
  // last completed job, shown in STATUS (CSR protocol)
  logic         e_special, e_align, e_internal, e_axi, e_cfg, e_stray;
  logic [15:0]  done_seq;
  logic [3:0]   phase;

  // ---------------- descriptor queue ----------------
  // descriptor (8 x 32-bit little-endian words, one 256-bit beat):
  //   w0 W_BASE, w1 W_LEN, w2 ACT_BASE, w3 RES_BASE,
  //   w4 [7:0] NB, [15:8] ACT_NB, [23:16] K, [24] ACT_SEL, [25] LOAD_ACT, [31:26] 0,
  //   w5 [15:0] GROUPS, [31:16] 0, w6 JOB_SEQ, w7 reserved (0)
  (* ram_style = "block" *) logic [255:0] dq_mem [QDEPTH];
  logic           dq_we;
  logic [QAW-1:0] dq_waddr, dq_raddr;
  logic [255:0]   dq_wdata, dq_rdata;
  always_ff @(posedge clk) begin
    if (dq_we) dq_mem[dq_waddr] <= dq_wdata;
    dq_rdata <= dq_mem[dq_raddr];
  end

  // completion records: [31:16] JOB_SEQ, [7:2] error bits as STATUS, [1] DONE
  (* ram_style = "block" *) logic [31:0] rec_mem [QDEPTH];
  logic           rec_we;
  logic [QAW-1:0] rec_waddr, rec_raddr;
  logic [31:0]    rec_wdata, rec_rdata;
  always_ff @(posedge clk) begin
    if (rec_we) rec_mem[rec_waddr] <= rec_wdata;
    rec_rdata <= rec_mem[rec_raddr];
  end

  // ---------------- read path ----------------
  logic        rd_cmd_valid, rd_cmd_ready, rd_ar_fire, rd_ar_first, rd_credit_stall;
  logic        rd_accept, rd_err_stray, rd_err_rlast;
  logic [31:0] rd_cmd_addr, rd_cmd_beats;
  logic [15:0] rd_inflight;
  logic        f_dvalid, f_pop, f_overflow;
  logic [257:0] f_dout_all;
  wire  [255:0] f_dout = f_dout_all[255:0];
  wire          f_rresp_err = f_dout_all[256];   // SLVERR/DECERR on this beat
  wire          f_rlast_err = f_dout_all[257];   // RLAST did not match the burst length on this beat

  fwe_axi_rd #(.BURST(BURST), .DEPTH(RDEPTH)) u_rd (
    .clk(clk), .rst(rst),
    .cmd_valid(rd_cmd_valid), .cmd_addr(rd_cmd_addr), .cmd_beats(rd_cmd_beats), .cmd_ready(rd_cmd_ready),
    .araddr(m_axi_araddr), .arlen(m_axi_arlen), .arvalid(m_axi_arvalid), .arready(m_axi_arready),
    .rbeat(m_axi_rvalid), .rlast(m_axi_rlast), .accept(rd_accept), .err_stray(rd_err_stray),
    .err_rlast(rd_err_rlast), .pop(f_pop), .ar_fire(rd_ar_fire), .ar_first(rd_ar_first),
    .credit_stall(rd_credit_stall), .inflight(rd_inflight));

  // The R beat is pushed one cycle after it arrives, together with its response and the reader's RLAST check
  // (err_rlast is registered on the same beat), so every beat carries its own error flags to the stage that
  // consumes it. The reader's credit counts FIFO pops, so the extra cycle needs no room of its own.
  logic         f_push_q;
  logic [255:0] f_data_q;
  logic         f_rresp_q;
  always_ff @(posedge clk) begin
    f_push_q  <= rst ? 1'b0 : rd_accept;
    f_data_q  <= m_axi_rdata;
    f_rresp_q <= (m_axi_rresp != 2'b00);
  end

  fwe_rd_fifo #(.W(258), .DEPTH(RDEPTH)) u_fifo (
    .clk(clk), .rst(rst), .push(f_push_q), .din({rd_err_rlast, f_rresp_q, f_data_q}), .pop(f_pop),
    .dout(f_dout_all), .dvalid(f_dvalid), .overflow(f_overflow));

  // ---------------- job record passed I -> C ----------------
  typedef struct packed {
    logic          skip;        // refused configuration: no reads, ERR_CFG record
    logic          load;
    logic          sel;
    logic          last;        // last job of the batch
    logic [KW-1:0] k;
    logic [7:0]    nb;
    logic [7:0]    act_nb;
    logic [15:0]   groups;
    logic [31:0]   w_total;     // weight beats
    logic [10:0]   act_beats;   // beats per activation blob
    logic [15:0]   seq;
    logic [31:0]   res_base;
  } job_t;

  job_t           icq [JQ];
  logic [JAW:0]   icq_wp, icq_rp;
  wire            icq_empty = (icq_wp == icq_rp);
  wire            icq_full  = (icq_wp[JAW] != icq_rp[JAW]) && (icq_wp[JAW-1:0] == icq_rp[JAW-1:0]);
  logic           icq_push, icq_pop;   // blocking temporaries of the main always_ff, read nowhere else
  job_t           icq_din;

  // ---------------- job record passed C -> W ----------------
  typedef struct packed {
    logic          skip;
    logic [15:0]   seq;
    logic [31:0]   res_base;
  } wjob_t;

  wjob_t          wq [JQ];
  logic [JAW:0]   wq_wp, wq_rp;
  wire            wq_empty = (wq_wp == wq_rp);
  wire            wq_full  = (wq_wp[JAW] != wq_rp[JAW]) && (wq_wp[JAW-1:0] == wq_rp[JAW-1:0]);
  logic           wq_push, wq_pop;     // blocking temporaries of the main always_ff, read nowhere else
  wjob_t          wq_din;
  wjob_t          wq_head;
  assign wq_head = wq[wq_rp[JAW-1:0]];

  // Per-slot error bits of started jobs, indexed by the W-queue slot: C writes its own (activation and weight
  // read errors, read-path invariants) when the job's weight stream ends, the dot core's flags are written when
  // its job is done. Each array has one writer.
  logic [1:0]     c_err_arr [JQ];   // {internal, axi}
  logic [2:0]     d_err_arr [JQ];   // {internal, align, special}

  // ---------------- engine ----------------
  logic        d_start, d_busy, d_done, d_special, d_align, d_internal;
  logic [31:0] res_tdata;
  logic        res_tvalid, res_tready, res_tlast;

  logic [1:0]     c_err_acc;        // {internal, axi} of the C job so far

  // C-stage job (latched from the I->C queue)
  job_t          cj;
  logic [JAW-1:0] cj_slot;          // W-queue slot of the C job (set at its dot start)

  // activation copy
  logic [10:0]  a_cnt;
  logic [KW-1:0] a_col;
  logic [255:0] a_lo;
  logic         a_wr_en;
  logic [KW-1:0] a_wr_col;
  logic [8:0]   a_wr_addr;
  logic [511:0] a_wr_data;
  logic         sc_busy;
  logic [2:0]   sc_i;
  logic [7:0]   sc_idx;
  logic [KW-1:0] sc_col;
  logic [255:0] sc_reg;
  logic         a_wd_en;
  logic [KW-1:0] a_wd_col;
  logic [6:0]   a_wd_addr;
  logic [31:0]  a_wd_data;
  logic         a_more, a_last_blob, a_in_qs;
  wire  [10:0]  a_qs_beats = {cj.act_nb, 3'd0};

  typedef enum logic [2:0] {C_IDLE, C_FETCH, C_ACTWAIT, C_ACT, C_ACT_END, C_DSTART, C_RUN} cst_t;
  cst_t cst;

  // dot core: the job it runs (or was last started on)
  logic          dot_sel;
  logic [JAW-1:0] dot_slot;
  wire           dot_running = d_busy || d_start;

  wire a_pop = (cst == C_ACT) && f_dvalid && a_more && (a_in_qs || !sc_busy);

  // descriptor fetch
  logic [QAW:0] fe_cnt;          // descriptor beats received
  wire  fe_pop = (cst == C_FETCH) && f_dvalid;

  // weight stream
  logic [31:0]  w_cnt;
  logic         w_more, w_last;
  logic         w_tready;
  wire          w_open = (cst == C_RUN) && w_more;
  wire          w_tvalid = w_open && f_dvalid;
  wire          w_fire = w_tvalid && w_tready;
  assign f_pop = a_pop || w_fire || fe_pop;

  fwe_dot_top #(.R(R), .LAT(LAT), .FDEPTH(FDEPTH), .K_MAX(K_MAX)) u_dot (
    .clk(clk), .rst(rst),
    .s_axis_w_tdata(f_dout), .s_axis_w_tvalid(w_tvalid), .s_axis_w_tready(w_tready),
    .s_axis_w_tlast(w_last),
    .act_wr_en(a_wr_en), .act_wr_col(a_wr_col), .act_wr_buf(cj.sel), .act_wr_addr(a_wr_addr),
    .act_wr_data(a_wr_data),
    .act_wd_en(a_wd_en), .act_wd_col(a_wd_col), .act_wd_buf(cj.sel), .act_wd_addr(a_wd_addr),
    .act_wd_data(a_wd_data),
    .m_axis_res_tdata(res_tdata), .m_axis_res_tvalid(res_tvalid), .m_axis_res_tready(res_tready),
    .m_axis_res_tlast(res_tlast),
    .cfg_k(cj.k), .cfg_nb(cj.nb), .cfg_groups(cj.groups), .cfg_act_sel(cj.sel), .start(d_start),
    .busy(d_busy), .done(d_done), .err_special(d_special), .err_align(d_align), .err_internal(d_internal));

  // ---------------- result writer ----------------
  logic        wr_start, wr_done, wr_err, wr_err_stray;
  logic [31:0] wr_rows, wr_base;

  fwe_axi_wr #(.WDEPTH(WDEPTH)) u_wr (
    .clk(clk), .rst(rst), .start(wr_start), .base(wr_base),
    .s_tdata(res_tdata), .s_tvalid(res_tvalid), .s_tready(res_tready), .s_tlast(res_tlast),
    .awaddr(m_axi_awaddr), .awlen(m_axi_awlen), .awvalid(m_axi_awvalid), .awready(m_axi_awready),
    .wdata(m_axi_wdata), .wstrb(m_axi_wstrb), .wlast(m_axi_wlast), .wvalid(m_axi_wvalid), .wready(m_axi_wready),
    .bresp(m_axi_bresp), .bvalid(m_axi_bvalid),
    .done(wr_done), .err_resp(wr_err), .err_stray(wr_err_stray), .rows(wr_rows));

  // =====================================================================================================
  // I stage: descriptor -> checks -> read commands
  // =====================================================================================================
  typedef enum logic [3:0] {I_IDLE, I_FETCH, I_FWAIT, I_RD0, I_RD, I_DESC, I_CHK1, I_CHK2, I_CHK3, I_CMD, I_END} ist_t;
  ist_t ist;

  logic [QAW:0]  i_idx;
  logic [31:0]   i_w_base, i_w_len, i_act_base, i_res_base;
  logic [7:0]    i_nb, i_act_nb, i_kf;
  logic [15:0]   i_groups, i_seq;
  logic          i_sel, i_load, i_hi_bad;   // i_hi_bad: reserved descriptor bits set
  logic [23:0]   i_gn;
  logic [34:0]   i_wlen_exp;
  logic [32:0]   i_w_end, i_res_end, i_act_end;
  logic [10:0]   i_act_beats;
  logic [31:0]   i_act_beats_total, i_w_total;
  logic          i_cmd_w;           // next command: 0 activation, 1 weights
  logic [7:0]    h_nb [2];          // super-blocks last loaded into each activation half (0: none since reset)
  logic [KW-1:0] h_k [2];           // columns last loaded into each activation half
  logic          h_poison [2];      // the half's last load copy saw an error: jobs reading it get ERR_AXI
  logic          fetch_go, fetch_done;  // I asks C to fetch; C reports the fetch finished
  logic          fetch_bad;         // SLVERR/RLAST error on a descriptor beat
  logic          i_done;            // every job of the batch issued (or refused)
  logic          first_w_cmd;       // the batch's first weight command not issued yet
  logic [31:0]   rd_beats_issued;   // read beats commanded since the batch start
  logic [31:0]   lat_target;        // rx count at which the first weight beat arrives
  logic          cur_cmd_w;         // the reader's current command is a weight command

  // =====================================================================================================
  // W stage
  // =====================================================================================================
  logic         wr_active;          // the writer runs the W-queue head
  logic [1:0]   wr_arm;             // cycles since wr_start (writer `done` is stale for two cycles)
  logic         w_err_axi;          // BRESP error while the writer ran the head job
  logic [JAW:0] d_done_cnt;         // dot jobs done and not yet retired by W
  logic [31:0]  rows_sum;           // floats written in the batch

  // counters
  logic [31:0] c_total, c_act, c_w, c_beats, c_stall_ddr, c_stall_out, c_lat, c_drain;
  logic [15:0] c_outst;
  logic [63:0] c_free;
  logic        w_rx_seen, w_cyc_on, lat_on, w_all_fed;
  logic [31:0] rx_cnt;

  // M4 DDR4/MIG diagnostic counters (accumulated over the weight-stream window w_cyc_on)
  logic [39:0] mig_dbg_q;
  wire         mig_tap_ok = (mig_dbg_q[39:32] == 8'hA5) && mig_dbg_q[0];
  logic [63:0] c_outst_sum, c_mig_outst_sum;
  logic [31:0] c_ar_stall, c_credit_stall;
  logic [31:0] c_r_gap_cyc, c_r_gap_cnt, c_r_gap_max, r_gap_run;
  logic        r_prev_valid;
  logic [15:0] mig_rd_outst, c_mig_outst_max;
  logic [31:0] c_mig_rdy_low, c_mig_cmd_acc, c_mig_app_stall, c_mig_shim_starve, c_mig_saxi_idle;
  logic [31:0] c_mig_rdv_gap_cyc, c_mig_rdv_gap_cnt, c_mig_rdv_gap_max, mig_rdv_gap_run;
  logic        mig_rdv_seen, mig_rdv_prev;
  logic [31:0] c_mig_ref_cyc, c_mig_per_cyc, c_mig_act_cnt, c_mig_pre_cnt, c_mig_pre_act_wait;
  logic [31:0] c_mig_cas_stall, c_mig_hol_stall, c_mig_bg0_cas, c_mig_bg1_cas;
  logic [31:0] c_mig_txn_full, c_mig_cas_full;
  logic [31:0] c_mig_fsm_acc [4];

  wire batch_start = !busy && (ctrl_start || ctrl_qstart);
  // A contiguous region must stay wholly inside DDR4 [0, 2 GiB) or wholly inside UltraRAM [2 GiB, 2 GiB + URAM_BYTES).
  function automatic logic region_ok(input logic [31:0] base, input logic [32:0] end_addr);
    return (end_addr <= 33'h0_8000_0000)
           || ((URAM_BYTES > 0)
               && (33'(base) >= 33'h0_8000_0000)
               && (end_addr <= (33'h0_8000_0000 + 33'(URAM_BYTES))));
  endfunction
  // Q_BASE/Q_COUNT checks at Q_CTRL.START (the region must be beat aligned and inside one valid memory window)
  wire [32:0] q_end = 33'(r_q_base) + {r_q_count, 5'd0};
  wire        q_cfg_ok = (r_q_base[4:0] == 5'd0) && (r_q_count != 0) && (r_q_count <= 32'(QDEPTH))
                         && (r_q_count[31:QAW+1] == '0) && region_ok(r_q_base, q_end);

  always_ff @(posedge clk) begin
    if (rst) begin
      busy <= 1'b0;
      st_done <= 1'b0;
      {e_special, e_align, e_internal, e_axi, e_cfg} <= '0;
      e_stray <= 1'b0;
      done_seq <= '0;
      q_fetch_err <= 1'b0;
      q_errs <= '0;
      q_mode <= 1'b0;
      n_jobs <= '0;
      n_done <= '0;
      dq_we <= 1'b0;
      rec_we <= 1'b0;
      ist <= I_IDLE;
      cst <= C_IDLE;
      rd_cmd_valid <= 1'b0;
      d_start <= 1'b0;
      wr_start <= 1'b0;
      a_wr_en <= 1'b0;
      a_wd_en <= 1'b0;
      sc_busy <= 1'b0;
      h_nb[0] <= '0;
      h_nb[1] <= '0;
      h_k[0] <= '0;
      h_k[1] <= '0;
      h_poison[0] <= 1'b0;
      h_poison[1] <= 1'b0;
      icq_wp <= '0;
      icq_rp <= '0;
      wq_wp <= '0;
      wq_rp <= '0;
      fetch_go <= 1'b0;
      fetch_done <= 1'b0;
      fetch_bad <= 1'b0;
      i_done <= 1'b0;
      wr_active <= 1'b0;
      wr_arm <= '0;
      d_done_cnt <= '0;
      dot_sel <= 1'b0;
      dot_slot <= '0;
      w_more <= 1'b0;
      cur_cmd_w <= 1'b0;
    end else begin
      dq_we <= 1'b0;
      rec_we <= 1'b0;
      d_start <= 1'b0;
      wr_start <= 1'b0;
      rd_cmd_valid <= 1'b0;
      a_wr_en <= 1'b0;
      a_wd_en <= 1'b0;
      icq_push = 1'b0;
      icq_pop = 1'b0;
      wq_push = 1'b0;
      wq_pop = 1'b0;

      if (ctrl_clear && !busy) begin
        st_done <= 1'b0;
        {e_special, e_align, e_internal, e_axi, e_cfg} <= '0;
        e_stray <= 1'b0;
        q_fetch_err <= 1'b0;
        q_errs <= '0;
        n_done <= '0;
        // the host clears after reading the errors; it must reload a half whose load failed before reusing it
        h_poison[0] <= 1'b0;
        h_poison[1] <= 1'b0;
      end
      if (rd_err_stray || wr_err_stray) e_stray <= 1'b1;   // not cleared by START

      // ---------------- batch start ----------------
      if (batch_start) begin
        busy <= 1'b1;
        st_done <= 1'b0;
        {e_special, e_align, e_internal, e_axi, e_cfg} <= '0;
        q_fetch_err <= 1'b0;
        q_errs <= '0;
        n_done <= '0;
        i_done <= 1'b0;
        fetch_done <= 1'b0;
        fetch_bad <= 1'b0;
        first_w_cmd <= 1'b1;
        rd_beats_issued <= '0;
        rows_sum <= '0;
        q_mode <= ctrl_qstart && !ctrl_start;
        if (ctrl_start) begin
          // CSR path: the job registers become descriptor slot 0
          dq_we    <= 1'b1;
          dq_waddr <= '0;
          dq_wdata <= {32'd0, r_job_seq, {16'd0, r_groups},
                       {6'd0, ctrl_load, r_act_sel, 8'(r_k), r_act_nb, r_nb},
                       r_res_base, r_act_base, r_w_len, r_w_base};
          n_jobs <= (QAW+1)'(1);
          i_idx  <= '0;
          ist    <= I_RD0;     // slot 0 is written at the end of the next cycle
        end else if (q_cfg_ok) begin
          n_jobs <= r_q_count[QAW:0];
          i_idx  <= '0;
          ist    <= I_FETCH;
        end else begin
          // refused queue configuration: the batch ends at once with no AXI traffic and no records
          q_fetch_err <= 1'b1;
          busy <= 1'b0;
          st_done <= 1'b1;
          ist <= I_IDLE;
        end
      end

      // ---------------- I stage ----------------
      case (ist)
        I_IDLE: ;
        I_FETCH: begin
          if (!rd_cmd_valid && rd_cmd_ready) begin
            rd_cmd_valid <= 1'b1;
            rd_cmd_addr  <= r_q_base;
            rd_cmd_beats <= 32'(n_jobs);
            rd_beats_issued <= 32'(n_jobs);
            cur_cmd_w <= 1'b0;
            fetch_go <= 1'b1;
            ist <= I_FWAIT;
          end
        end
        I_FWAIT: begin
          if (fetch_done) begin
            fetch_done <= 1'b0;
            if (fetch_bad) begin
              // no job runs: the batch ends with Q_STATUS.FETCH_ERR
              q_fetch_err <= 1'b1;
              busy <= 1'b0;
              st_done <= 1'b1;
              ist <= I_IDLE;
            end else ist <= I_RD;
          end
        end
        I_RD0: ist <= I_RD;
        I_RD: ist <= I_DESC;    // dq_raddr = i_idx; the RAM output is valid in I_DESC
        I_DESC: begin
          i_w_base   <= dq_rdata[31:0];
          i_w_len    <= dq_rdata[63:32];
          i_act_base <= dq_rdata[95:64];
          i_res_base <= dq_rdata[127:96];
          i_nb       <= dq_rdata[135:128];
          i_act_nb   <= dq_rdata[143:136];
          i_kf       <= dq_rdata[151:144];
          i_sel      <= dq_rdata[152];
          i_load     <= dq_rdata[153];
          i_groups   <= dq_rdata[175:160];
          i_hi_bad   <= (dq_rdata[159:154] != 0) || (dq_rdata[191:176] != 0);
          i_seq      <= dq_rdata[207:192];
          ist <= I_CHK1;
        end
        I_CHK1: begin
          i_gn        <= 24'(i_groups) * 24'(i_nb);
          i_act_beats <= {i_act_nb, 3'd0} + 11'((i_act_nb + 8'd7) >> 3);
          i_w_total   <= {5'd0, i_w_len[31:5]};
          ist <= I_CHK2;
        end
        I_CHK2: begin
          i_wlen_exp <= 35'(i_gn) * 35'd544;
          i_w_end    <= 33'(i_w_base) + 33'(i_w_len);
          // rows * K floats of 4 bytes; an odd groups*K count ends in a half-written beat, padded to 32 bytes
          i_res_end  <= 33'(i_res_base) + 33'({i_groups, 4'd0}) * 33'(i_kf[KW-1:0])
                        + ((i_groups[0] && i_kf[0]) ? 33'd16 : 33'd0);
          i_act_beats_total <= 32'(i_act_beats) * 32'(i_kf[KW-1:0]);
          i_act_end  <= 33'(i_act_base) + 33'({i_act_beats, 5'd0}) * 33'(i_kf[KW-1:0]);
          ist <= I_CHK3;
        end
        I_CHK3: begin
          if (!icq_full) begin
            logic ok;
            logic [KW-1:0] k;
            k = i_kf[KW-1:0];
            ok = !i_hi_bad && (i_nb != 0) && (i_nb <= 8'(NB_MAX)) && (i_groups != 0)
                 && (i_kf != 0) && (i_kf <= 8'(K_MAX))
                 && (i_w_base[11:0] == 12'd0) && (35'(i_w_len) == i_wlen_exp)
                 && region_ok(i_w_base, i_w_end)
                 && (i_res_base[11:0] == 12'd0)
                 && region_ok(i_res_base, i_res_end)
                 // the result region must not overlap the weights it is computed from (the writer runs while
                 // weight reads are still issued, with no ordering between AR and AW)
                 && !((i_res_end > 33'(i_w_base)) && (i_w_end > 33'(i_res_base)));
            // the dot core reads NB activation blocks in every column: the copy, or the resident half, must
            // cover all of them for all K columns (a half loaded with fewer columns has stale data beyond)
            if (i_load)
              ok = ok && (i_act_base[4:0] == 5'd0) && (i_act_nb >= i_nb) && (i_act_nb <= 8'(NB_MAX))
                      && region_ok(i_act_base, i_act_end)
                      && !((i_res_end > 33'(i_act_base)) && (i_act_end > 33'(i_res_base)));
            else
              ok = ok && (h_nb[i_sel] >= i_nb) && (h_k[i_sel] >= k);
            icq_push = 1'b1;
            icq_din.skip      = !ok;
            icq_din.load      = i_load;
            icq_din.sel       = i_sel;
            icq_din.last      = (i_idx + 1'b1 == n_jobs);
            icq_din.k         = k;
            icq_din.nb        = i_nb;
            icq_din.act_nb    = i_act_nb;
            icq_din.groups    = i_groups;
            icq_din.w_total   = i_w_total;
            icq_din.act_beats = i_act_beats;
            icq_din.seq       = i_seq;
            icq_din.res_base  = i_res_base;
            if (ok && i_load) begin
              h_nb[i_sel] <= i_act_nb;
              h_k[i_sel]  <= k;
            end
            i_cmd_w <= !i_load;
            ist <= ok ? I_CMD : I_END;
          end
        end
        I_CMD: begin
          if (!rd_cmd_valid && rd_cmd_ready) begin
            rd_cmd_valid <= 1'b1;
            cur_cmd_w <= i_cmd_w;
            if (!i_cmd_w) begin
              rd_cmd_addr  <= i_act_base;
              rd_cmd_beats <= i_act_beats_total;
              rd_beats_issued <= rd_beats_issued + i_act_beats_total;
              i_cmd_w <= 1'b1;
            end else begin
              rd_cmd_addr  <= i_w_base;
              rd_cmd_beats <= i_w_total;
              rd_beats_issued <= rd_beats_issued + i_w_total;
              if (first_w_cmd) lat_target <= rd_beats_issued;
              first_w_cmd <= 1'b0;
              ist <= I_END;
            end
          end
        end
        I_END: begin
          if (i_idx + 1'b1 == n_jobs) begin
            i_done <= 1'b1;
            ist <= I_IDLE;
          end else begin
            i_idx <= i_idx + 1'b1;
            ist <= I_RD;
          end
        end
        default: ist <= I_IDLE;
      endcase

      // ---------------- C stage ----------------
      case (cst)
        C_IDLE: begin
          if (fetch_go) begin
            fetch_go <= 1'b0;
            fe_cnt <= '0;
            cst <= C_FETCH;
          end else if (!icq_empty) begin
            job_t h;
            h = icq[icq_rp[JAW-1:0]];
            if (h.skip) begin
              // refused job: straight to W, in order
              if (!wq_full) begin
                icq_pop = 1'b1;
                wq_push = 1'b1;
                wq_din.skip = 1'b1;
                wq_din.seq = h.seq;
                wq_din.res_base = h.res_base;
              end
            end else begin
              icq_pop = 1'b1;
              cj <= h;
              cst <= h.load ? C_ACTWAIT : C_DSTART;
            end
          end
        end
        C_FETCH: begin
          if (fe_pop) begin
            dq_we    <= 1'b1;
            dq_waddr <= fe_cnt[QAW-1:0];
            dq_wdata <= f_dout;
            if (f_rresp_err || f_rlast_err) fetch_bad <= 1'b1;
            fe_cnt <= fe_cnt + 1'b1;
            if (fe_cnt + 1'b1 == n_jobs) begin
              fetch_done <= 1'b1;
              cst <= C_IDLE;
            end
          end
        end
        C_ACTWAIT: begin
          // the copy may not overwrite the half the dot core is reading
          if (!(dot_running && dot_sel == cj.sel)) begin
            a_cnt <= '0;
            a_col <= '0;
            a_more <= 1'b1;
            a_last_blob <= (cj.k == KW'(1));
            a_in_qs <= 1'b1;
            sc_busy <= 1'b0;
            c_err_acc <= '0;
            cst <= C_ACT;
          end
        end
        C_ACT: begin
          if (a_pop) begin
            if (f_rresp_err) c_err_acc[0] <= 1'b1;
            if (f_rlast_err) c_err_acc[1] <= 1'b1;
            // blob boundary: the last beat of a column's blob moves to the next column (or ends the copy)
            if (a_cnt + 11'd1 == cj.act_beats) begin
              a_cnt <= '0;
              a_col <= a_col + 1'b1;
              a_more <= !a_last_blob;
              a_last_blob <= (a_col + 1'b1 == cj.k - 1);
              a_in_qs <= 1'b1;
            end else begin
              a_cnt <= a_cnt + 11'd1;
              a_in_qs <= (a_cnt + 11'd1 < a_qs_beats);
            end
            if (a_cnt < a_qs_beats) begin
              if (!a_cnt[0]) a_lo <= f_dout;
              else begin
                a_wr_en   <= 1'b1;
                a_wr_col  <= a_col;
                a_wr_addr <= a_cnt[9:1];
                a_wr_data <= {f_dout, a_lo};
              end
            end else begin
              sc_reg  <= f_dout;
              sc_col  <= a_col;
              sc_busy <= 1'b1;
              sc_i    <= 3'd0;
              sc_idx  <= {a_cnt[7:0] - a_qs_beats[7:0], 3'd0};  // (a_cnt - 8 * act_nb) * 8
            end
          end
          if (sc_busy) begin
            a_wd_en   <= 1'b1;
            a_wd_col  <= sc_col;
            a_wd_addr <= sc_idx[6:0] + 7'(sc_i);
            a_wd_data <= sc_reg[32*sc_i +: 32];
            sc_i <= sc_i + 3'd1;
            if (sc_i == 3'd7 || (sc_idx + 8'(sc_i) + 8'd1) >= cj.act_nb) sc_busy <= 1'b0;
          end
          if (!a_more && !sc_busy) cst <= C_ACT_END;
        end
        C_ACT_END: begin
          // last act_buf write lands; c_err_acc holds every activation beat's flags by now
          h_poison[cj.sel] <= (c_err_acc != '0);
          cst <= C_DSTART;
        end
        C_DSTART: begin
          if (!dot_running && !wq_full) begin
            d_start  <= 1'b1;
            dot_sel  <= cj.sel;
            dot_slot <= wq_wp[JAW-1:0];
            cj_slot  <= wq_wp[JAW-1:0];
            wq_push = 1'b1;
            wq_din.skip = 1'b0;
            wq_din.seq = cj.seq;
            wq_din.res_base = cj.res_base;
            // a job on a resident half starts with that half's poison as its read error
            if (!cj.load) c_err_acc <= {1'b0, h_poison[cj.sel]};
            w_cnt  <= '0;
            w_more <= 1'b1;                      // w_total >= 17 for any accepted job
            w_last <= (cj.w_total == 32'd1);
            cst <= C_RUN;
          end
        end
        C_RUN: begin
          if (w_fire) begin
            if (f_rresp_err) c_err_acc[0] <= 1'b1;
            if (f_rlast_err) c_err_acc[1] <= 1'b1;
            w_cnt  <= w_cnt + 32'd1;
            w_more <= !w_last;
            w_last <= (w_cnt + 32'd2 == cj.w_total);
            if (w_last) begin
              c_err_arr[cj_slot] <= {c_err_acc[1] | f_rlast_err | f_overflow,
                                     c_err_acc[0] | f_rresp_err};
              cst <= C_IDLE;
            end
          end
        end
        default: cst <= C_IDLE;
      endcase

      // dot core flags, final when its job is done (the core clears them at its next start)
      if (d_done) d_err_arr[dot_slot] <= {d_internal, d_align, d_special};

      // ---------------- W stage ----------------
      if (wr_arm != 0) wr_arm <= wr_arm - 2'd1;
      if (wr_active && wr_err) w_err_axi <= 1'b1;
      begin
        logic dd_inc, dd_dec;
        dd_inc = d_done;
        dd_dec = 1'b0;
        if (!wq_empty) begin
          if (wq_head.skip) begin
            wq_pop = 1'b1;
            rec_we    <= 1'b1;
            rec_waddr <= n_done[QAW-1:0];
            rec_wdata <= {wq_head.seq, 8'd0, 1'b0, 1'b1, 4'b0000, 1'b1, 1'b0};
            n_done    <= n_done + 1'b1;
            done_seq  <= wq_head.seq;
            {e_special, e_align, e_internal, e_axi, e_cfg} <= 5'b00001;
            q_errs[4] <= 1'b1;
            if (n_done + 1'b1 == n_jobs) begin
              busy <= 1'b0;
              st_done <= 1'b1;
            end
          end else if (!wr_active) begin
            wr_start  <= 1'b1;
            wr_base   <= wq_head.res_base;
            wr_active <= 1'b1;
            wr_arm    <= 2'd3;
            w_err_axi <= 1'b0;
          end else if (wr_arm == 0 && wr_done && (d_done_cnt != 0)) begin
            logic [1:0] ce;
            logic [2:0] de;
            logic       eax;
            ce = c_err_arr[wq_rp[JAW-1:0]];
            de = d_err_arr[wq_rp[JAW-1:0]];
            eax = ce[0] | w_err_axi | (wr_err);
            wq_pop = 1'b1;
            dd_dec = 1'b1;
            wr_active <= 1'b0;
            rec_we    <= 1'b1;
            rec_waddr <= n_done[QAW-1:0];
            // [7] stray (global, not per job) [6] cfg [5] axi [4] internal [3] align [2] special [1] done
            rec_wdata <= {wq_head.seq, 8'd0, 1'b0, 1'b0, eax, ce[1] | de[2], de[1], de[0], 1'b1, 1'b0};
            n_done    <= n_done + 1'b1;
            rows_sum  <= rows_sum + wr_rows;
            done_seq  <= wq_head.seq;
            e_special <= de[0];
            e_align   <= de[1];
            e_internal <= ce[1] | de[2];
            e_axi     <= eax;
            e_cfg     <= 1'b0;
            q_errs    <= q_errs | {1'b0, 1'b0, eax, ce[1] | de[2], de[1], de[0]};
            if (n_done + 1'b1 == n_jobs) begin
              busy <= 1'b0;
              st_done <= 1'b1;
            end
          end
        end
        d_done_cnt <= d_done_cnt + (dd_inc ? 1'b1 : 1'b0) - (dd_dec ? 1'b1 : 1'b0);
      end
      // a stray beat while the batch runs is a batch error (Q_STATUS.ERR, Q_ERRS [7]); after this assignment so
      // a record written in the same cycle cannot drop it
      if (busy && (rd_err_stray || wr_err_stray)) q_errs[5] <= 1'b1;

      if (icq_push) begin
        icq[icq_wp[JAW-1:0]] <= icq_din;
        icq_wp <= icq_wp + 1'b1;
      end
      if (icq_pop)  icq_rp <= icq_rp + 1'b1;
      if (wq_push) begin
        wq[wq_wp[JAW-1:0]] <= wq_din;
        wq_wp <= wq_wp + 1'b1;
      end
      if (wq_pop)   wq_rp <= wq_rp + 1'b1;
    end
  end

  assign dq_raddr = i_idx[QAW-1:0];

  // The scale index: (a_cnt - 8 * act_nb) is the scale beat number, at most 15, so 8 bits are enough.
  // a_cnt and a_qs_beats fit 11 bits; their low 8 bits give the difference modulo 256, which is exact here.

  always_comb begin
    case (cst)
      C_ACTWAIT, C_ACT, C_ACT_END: phase = 4'd1;
      C_DSTART, C_RUN:             phase = 4'd2;
      C_FETCH:                     phase = 4'd4;
      default:                     phase = busy ? 4'd3 : 4'd0;   // 3: draining (dot core, writer)
    endcase
  end

  // ---------------- counters (per batch) ----------------
  always_ff @(posedge clk) begin
    mig_dbg_q <= rst ? 40'd0 : mig_dbg;
    if (rst) begin
      c_free <= '0;
    end else begin
      c_free <= c_free + 64'd1;
    end
    if (rst || batch_start) begin
      c_total <= '0; c_act <= '0; c_w <= '0; c_beats <= '0; c_stall_ddr <= '0; c_stall_out <= '0;
      c_lat <= '0; c_drain <= '0; c_outst <= '0;
      w_rx_seen <= 1'b0; w_cyc_on <= 1'b0; lat_on <= 1'b0; rx_cnt <= '0; w_all_fed <= 1'b0;
      c_outst_sum <= '0; c_mig_outst_sum <= '0;
      c_ar_stall <= '0; c_credit_stall <= '0;
      c_r_gap_cyc <= '0; c_r_gap_cnt <= '0; c_r_gap_max <= '0; r_gap_run <= '0; r_prev_valid <= 1'b0;
      mig_rd_outst <= '0; c_mig_outst_max <= '0;
      c_mig_rdy_low <= '0; c_mig_cmd_acc <= '0; c_mig_app_stall <= '0;
      c_mig_shim_starve <= '0; c_mig_saxi_idle <= '0;
      c_mig_rdv_gap_cyc <= '0; c_mig_rdv_gap_cnt <= '0; c_mig_rdv_gap_max <= '0; mig_rdv_gap_run <= '0;
      mig_rdv_seen <= 1'b0; mig_rdv_prev <= 1'b0;
      c_mig_ref_cyc <= '0; c_mig_per_cyc <= '0; c_mig_act_cnt <= '0; c_mig_pre_cnt <= '0;
      c_mig_pre_act_wait <= '0; c_mig_cas_stall <= '0; c_mig_hol_stall <= '0;
      c_mig_bg0_cas <= '0; c_mig_bg1_cas <= '0;
      c_mig_txn_full <= '0; c_mig_cas_full <= '0;
      for (int g = 0; g < 4; g++) c_mig_fsm_acc[g] <= '0;
    end else if (busy) begin
      logic w_cyc_end;
      w_cyc_end = w_fire && w_last && cj.last;
      c_total <= c_total + 1;
      if (cst == C_ACT || cst == C_ACT_END) c_act <= c_act + 1;
      if (f_push_q) rx_cnt <= rx_cnt + 1;
      // the batch's first weight AR starts the weight-stream and latency counters
      if (rd_ar_first && cur_cmd_w && !w_rx_seen && !w_cyc_on) begin
        w_cyc_on <= 1'b1;
        lat_on   <= 1'b1;
      end
      if (lat_on) begin
        if (f_push_q && rx_cnt == lat_target) lat_on <= 1'b0;
        else c_lat <= c_lat + 1;
      end
      if (mig_tap_ok) begin
        logic [15:0] mig_outst_nxt;
        mig_outst_nxt = mig_rd_outst;
        if (mig_dbg_q[4] && !mig_dbg_q[5]) mig_outst_nxt = mig_rd_outst + 16'd1;
        else if (!mig_dbg_q[4] && mig_dbg_q[5] && mig_rd_outst != 16'd0) mig_outst_nxt = mig_rd_outst - 16'd1;
        mig_rd_outst <= mig_outst_nxt;
        if (mig_outst_nxt > c_mig_outst_max) c_mig_outst_max <= mig_outst_nxt;
      end
      if (w_cyc_on) begin
        c_w <= c_w + 1;
        c_outst_sum <= c_outst_sum + 64'(rd_inflight);
        if (m_axi_arvalid && !m_axi_arready) c_ar_stall <= c_ar_stall + 1;
        if (rd_credit_stall) c_credit_stall <= c_credit_stall + 1;
        if (rd_accept) begin
          r_prev_valid <= 1'b1;
          r_gap_run <= '0;
        end else if (w_rx_seen && rd_inflight != 16'd0 && !w_cyc_end) begin
          c_r_gap_cyc <= c_r_gap_cyc + 1;
          if (r_prev_valid) c_r_gap_cnt <= c_r_gap_cnt + 1;
          r_prev_valid <= 1'b0;
          r_gap_run <= r_gap_run + 1;
          if (r_gap_run + 32'd1 > c_r_gap_max) c_r_gap_max <= r_gap_run + 32'd1;
        end
        if (mig_tap_ok) begin
          c_mig_outst_sum <= c_mig_outst_sum + 64'(mig_rd_outst);
          if (!mig_dbg_q[2]) c_mig_rdy_low <= c_mig_rdy_low + 1;
          if (mig_dbg_q[1] && mig_dbg_q[2]) c_mig_cmd_acc <= c_mig_cmd_acc + 1;
          if (mig_dbg_q[1] && !mig_dbg_q[2]) c_mig_app_stall <= c_mig_app_stall + 1;
          if (!mig_dbg_q[1] && mig_dbg_q[2] && !mig_dbg_q[7]) c_mig_shim_starve <= c_mig_shim_starve + 1;
          if (!mig_dbg_q[1] && mig_dbg_q[2] && mig_dbg_q[7] && !mig_dbg_q[6]) c_mig_saxi_idle <= c_mig_saxi_idle + 1;
          if (mig_dbg_q[5]) begin
            mig_rdv_seen <= 1'b1;
            mig_rdv_prev <= 1'b1;
            mig_rdv_gap_run <= '0;
          end else if (mig_rdv_seen && mig_rd_outst != 16'd0 && !w_cyc_end) begin
            c_mig_rdv_gap_cyc <= c_mig_rdv_gap_cyc + 1;
            if (mig_rdv_prev) c_mig_rdv_gap_cnt <= c_mig_rdv_gap_cnt + 1;
            mig_rdv_prev <= 1'b0;
            mig_rdv_gap_run <= mig_rdv_gap_run + 1;
            if (mig_rdv_gap_run + 32'd1 > c_mig_rdv_gap_max) c_mig_rdv_gap_max <= mig_rdv_gap_run + 32'd1;
          end
          if (mig_dbg_q[14]) c_mig_ref_cyc <= c_mig_ref_cyc + 1;
          if (mig_dbg_q[15]) c_mig_per_cyc <= c_mig_per_cyc + 1;
          if (mig_dbg_q[18]) c_mig_act_cnt <= c_mig_act_cnt + 1;
          if (mig_dbg_q[19]) c_mig_pre_cnt <= c_mig_pre_cnt + 1;
          if (mig_dbg_q[21] || mig_dbg_q[22]) c_mig_pre_act_wait <= c_mig_pre_act_wait + 1;
          if (mig_dbg_q[17]) c_mig_cas_stall <= c_mig_cas_stall + 1;
          if (mig_dbg_q[23]) c_mig_hol_stall <= c_mig_hol_stall + 1;
          if (mig_dbg_q[16] && !mig_dbg_q[20]) c_mig_bg0_cas <= c_mig_bg0_cas + 1;
          if (mig_dbg_q[16] && mig_dbg_q[20])  c_mig_bg1_cas <= c_mig_bg1_cas + 1;
          if (mig_dbg_q[12]) c_mig_txn_full <= c_mig_txn_full + 1;
          if (mig_dbg_q[13]) c_mig_cas_full <= c_mig_cas_full + 1;
          for (int g = 0; g < 4; g++)
            if (mig_dbg_q[8 + g]) c_mig_fsm_acc[g] <= c_mig_fsm_acc[g] + 1;
        end
      end
      if (w_fire) begin
        c_beats <= c_beats + 1;
        w_rx_seen <= 1'b1;
        if (w_cyc_end) begin
          w_cyc_on <= 1'b0;
          w_all_fed <= 1'b1;
        end
      end
      if (cst == C_RUN && w_more && w_rx_seen) begin
        if (!f_dvalid) c_stall_ddr <= c_stall_ddr + 1;   // also counts cycles where both sides wait
        if (f_dvalid && !w_tready) c_stall_out <= c_stall_out + 1;
      end
      if (w_all_fed) c_drain <= c_drain + 1;
      if (rd_inflight > c_outst) c_outst <= rd_inflight;
    end
  end

  // ---------------- AXI4-Lite slave ----------------
  logic        aw_got, w_got;
  logic [10:0] aw_word;
  logic [31:0] w_data;
  logic        rd_pend;
  logic [10:0] ar_word;
  logic [31:0] free_hi_latch, outst_hi_latch, mig_outst_hi_latch;

  // Ready only out of reset: the AXI-Lite SmartConnect is in another reset domain (XDMA), so a request that
  // arrives while this block is held in reset must wait, not be accepted and lost.
  assign s_axil_awready = !rst && !aw_got;
  assign s_axil_wready  = !rst && !w_got;
  assign s_axil_bresp   = 2'b00;
  assign s_axil_rresp   = 2'b00;
  assign s_axil_arready = !rst && !rd_pend && !s_axil_rvalid;

  // completion records at byte offset 0x1000: the RAM is read in the AR cycle, its output is used in rd_pend
  assign rec_raddr = s_axil_araddr[QAW+1:2];

  always_ff @(posedge clk) begin
    if (rst) begin
      aw_got <= 1'b0;
      w_got <= 1'b0;
      s_axil_bvalid <= 1'b0;
      rd_pend <= 1'b0;
      s_axil_rvalid <= 1'b0;
      ctrl_start <= 1'b0;
      ctrl_load <= 1'b0;
      ctrl_clear <= 1'b0;
      ctrl_qstart <= 1'b0;
      r_w_base <= '0; r_w_len <= '0; r_nb <= '0; r_groups <= '0; r_act_sel <= 1'b0; r_act_base <= '0;
      r_act_nb <= '0; r_res_base <= '0; r_job_seq <= '0; r_scratch <= '0; r_k <= KW'(1);
      r_q_base <= '0; r_q_count <= '0;
      free_hi_latch <= '0; outst_hi_latch <= '0; mig_outst_hi_latch <= '0;
    end else begin
      ctrl_start <= 1'b0;
      ctrl_clear <= 1'b0;
      ctrl_qstart <= 1'b0;
      if (s_axil_awvalid && !aw_got) begin
        aw_got <= 1'b1;
        aw_word <= s_axil_awaddr[12:2];
      end
      if (s_axil_wvalid && !w_got) begin
        w_got <= 1'b1;
        // byte strobes are ignored: every write replaces the whole register (the host writes whole words)
        w_data <= s_axil_wdata;
      end
      if (s_axil_bvalid && s_axil_bready) s_axil_bvalid <= 1'b0;
      // CLEAR also resets K to 1: the register is sticky across jobs, and M1-protocol hosts never write
      // it, so a leftover K > 1 would corrupt every later K = 1 job of theirs until a reset.
      if (ctrl_clear && !busy) r_k <= KW'(1);
      if (aw_got && w_got && !s_axil_bvalid) begin
        aw_got <= 1'b0;
        w_got <= 1'b0;
        s_axil_bvalid <= 1'b1;
        case (aw_word)
          11'h002: begin  // CTRL
            ctrl_start <= w_data[0];
            ctrl_load  <= w_data[1];
            ctrl_clear <= w_data[2];
          end
          11'h004: r_w_base   <= w_data;
          11'h005: r_w_len    <= w_data;
          11'h006: r_nb       <= (w_data[31:8] != 0) ? 8'd0 : w_data[7:0];  // out of range reads back 0, fails the check
          11'h007: r_groups   <= (w_data[31:16] != 0) ? 16'd0 : w_data[15:0];
          11'h008: r_act_sel  <= w_data[0];
          11'h009: r_act_base <= w_data;
          11'h00A: r_act_nb   <= (w_data[31:8] != 0) ? 8'd0 : w_data[7:0];
          11'h00B: r_res_base <= w_data;
          11'h00C: r_job_seq  <= w_data;
          11'h00D: r_scratch  <= w_data;
          // K: columns per job, 1..K_MAX; 0 or above K_MAX reads back 0 and fails the check
          11'h00E: r_k        <= (w_data > 32'(K_MAX)) ? '0 : w_data[KW-1:0];
          11'h020: r_q_base   <= w_data;
          11'h021: r_q_count  <= w_data;
          11'h022: ctrl_qstart <= w_data[0];   // Q_CTRL
          default: ;
        endcase
      end

      if (s_axil_arvalid && s_axil_arready) begin
        rd_pend <= 1'b1;
        ar_word <= s_axil_araddr[12:2];
      end
      if (s_axil_rvalid && s_axil_rready) s_axil_rvalid <= 1'b0;
      if (rd_pend) begin
        rd_pend <= 1'b0;
        s_axil_rvalid <= 1'b1;
        if (ar_word[10]) begin
          // 0x1000 + 4 * i: completion record i (only the first QDEPTH words are records)
          s_axil_rdata <= (11'(ar_word[9:0]) < 11'(QDEPTH)) ? rec_rdata : 32'd0;
        end else begin
          case (ar_word)
            11'h000: s_axil_rdata <= ID_VALUE;
            11'h001: s_axil_rdata <= {8'(NB_MAX), 8'($clog2(FDEPTH)), 8'(LAT), 8'(R)};
            11'h003: s_axil_rdata <= {done_seq, 4'd0, phase, e_stray, e_cfg, e_axi, e_internal, e_align, e_special,
                                      st_done, busy};
            11'h004: s_axil_rdata <= r_w_base;
            11'h005: s_axil_rdata <= r_w_len;
            11'h006: s_axil_rdata <= 32'(r_nb);
            11'h007: s_axil_rdata <= 32'(r_groups);
            11'h008: s_axil_rdata <= 32'(r_act_sel);
            11'h009: s_axil_rdata <= r_act_base;
            11'h00A: s_axil_rdata <= 32'(r_act_nb);
            11'h00B: s_axil_rdata <= r_res_base;
            11'h00C: s_axil_rdata <= r_job_seq;
            11'h00D: s_axil_rdata <= r_scratch;
            11'h00E: s_axil_rdata <= 32'(r_k);
            // PARAMS2: [31:16] URAM_KIB (0 when URAM_BYTES == 0), [7:0] K_MAX
            11'h00F: s_axil_rdata <= {16'(URAM_BYTES >> 10), 8'd0, 8'(K_MAX)};
            11'h010: s_axil_rdata <= c_total;
            11'h011: s_axil_rdata <= c_act;
            11'h012: s_axil_rdata <= c_w;
            11'h013: s_axil_rdata <= c_beats;
            11'h014: s_axil_rdata <= c_stall_ddr;
            11'h015: s_axil_rdata <= c_stall_out;
            11'h016: s_axil_rdata <= c_lat;
            11'h017: s_axil_rdata <= 32'(c_outst);
            11'h018: s_axil_rdata <= rows_sum;
            11'h019: s_axil_rdata <= c_drain;
            11'h01C: begin
              s_axil_rdata  <= c_free[31:0];
              free_hi_latch <= c_free[63:32];
            end
            11'h01D: s_axil_rdata <= free_hi_latch;
            11'h020: s_axil_rdata <= r_q_base;
            11'h021: s_axil_rdata <= r_q_count;
            // Q_STATUS: [31:16] records written, [3] FETCH_ERR, [2] ERR (some record has error bits, or a stray
            // beat arrived during the batch), [1] DONE (batch finished), [0] BUSY
            11'h023: s_axil_rdata <= {16'(n_done), 12'd0, q_fetch_err, (q_errs != 0), st_done, busy};
            // Q_PARAMS: [15:0] QDEPTH, [23:16] descriptor format version
            11'h024: s_axil_rdata <= {8'd0, DESC_VERSION, 16'(QDEPTH)};
            // Q_ERRS: OR of the records' error bits, in the STATUS positions [7:2]; [7] stray during the batch
            11'h025: s_axil_rdata <= {24'd0, q_errs, 2'b00};
            // M4 DDR4/MIG diagnostic counters (0x0A0..0x124)
            11'h028: begin
              s_axil_rdata   <= c_outst_sum[31:0];
              outst_hi_latch <= c_outst_sum[63:32];
            end
            11'h029: s_axil_rdata <= outst_hi_latch;
            11'h02A: s_axil_rdata <= c_ar_stall;
            11'h02B: s_axil_rdata <= c_credit_stall;
            11'h02C: s_axil_rdata <= c_r_gap_cyc;
            11'h02D: s_axil_rdata <= c_r_gap_cnt;
            11'h02E: s_axil_rdata <= c_r_gap_max;
            11'h02F: s_axil_rdata <= {16'd0, mig_dbg_q[39:32], 7'd0, mig_tap_ok};
            11'h030: s_axil_rdata <= c_mig_rdy_low;
            11'h031: s_axil_rdata <= c_mig_cmd_acc;
            11'h032: s_axil_rdata <= c_mig_app_stall;
            11'h033: s_axil_rdata <= c_mig_shim_starve;
            11'h034: s_axil_rdata <= c_mig_saxi_idle;
            11'h035: s_axil_rdata <= c_mig_rdv_gap_cyc;
            11'h036: s_axil_rdata <= c_mig_rdv_gap_cnt;
            11'h037: s_axil_rdata <= c_mig_rdv_gap_max;
            11'h038: s_axil_rdata <= c_mig_ref_cyc;
            11'h039: s_axil_rdata <= c_mig_per_cyc;
            11'h03A: s_axil_rdata <= c_mig_act_cnt;
            11'h03B: s_axil_rdata <= c_mig_cas_stall;
            11'h03C: s_axil_rdata <= c_mig_hol_stall;
            11'h03D: s_axil_rdata <= c_mig_bg0_cas;
            11'h03E: s_axil_rdata <= c_mig_bg1_cas;
            11'h03F: s_axil_rdata <= c_mig_txn_full;
            11'h040: s_axil_rdata <= c_mig_cas_full;
            11'h041: s_axil_rdata <= c_mig_fsm_acc[0];
            11'h042: s_axil_rdata <= c_mig_fsm_acc[1];
            11'h043: s_axil_rdata <= c_mig_fsm_acc[2];
            11'h044: s_axil_rdata <= c_mig_fsm_acc[3];
            11'h045: begin
              s_axil_rdata       <= c_mig_outst_sum[31:0];
              mig_outst_hi_latch <= c_mig_outst_sum[63:32];
            end
            11'h046: s_axil_rdata <= mig_outst_hi_latch;
            11'h047: s_axil_rdata <= {16'd0, c_mig_outst_max};
            11'h048: s_axil_rdata <= c_mig_pre_act_wait;
            11'h049: s_axil_rdata <= c_mig_pre_cnt;
            default: s_axil_rdata <= 32'd0;
          endcase
        end
      end
    end
  end

endmodule
