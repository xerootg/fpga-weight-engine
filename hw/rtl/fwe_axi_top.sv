// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_axi_top: fwe_dot_top with an AXI4 master into DDR4 and an AXI4-Lite register block
// (docs/m1-hw-integration.md). One clock (the MIG ui_clk), active-high synchronous reset.
//
// Job: START latches the registers, checks them (a bad configuration sets ERR_CFG and DONE at once, with no AXI
// traffic), optionally copies the activation from DDR4 into act_buf (LOAD_ACT), starts fwe_dot_top, streams the
// weight region through the read FIFO, writes the result rows back to DDR4 and raises DONE after the last write
// response. The reader runs ahead: weight reads are issued as soon as the activation reads are out, so the
// weight data is already queued when the copy ends.
//
// Recovery: there is no abort. The DDR4 software reset (GPIO 1) also resets this block, but not the SmartConnects
// it talks through; it is safe only while the engine is idle. After a real hang, reprogram the FPGA and rescan
// PCIe (docs/m1-hw-integration.md section 4). R or B beats that arrive with nothing outstanding (left over from
// a reset) are dropped and set the sticky ERR_STRAY bit (cleared only by CLEAR).
module fwe_axi_top #(
    parameter int BURST  = 64,    // read burst, beats
    parameter int RDEPTH = 512,   // read FIFO, beats
    parameter int FDEPTH = 512,   // result FIFO in fwe_dot_top
    parameter int WDEPTH = 32     // result beat buffer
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
    output logic         m_axi_rready
);

  localparam int R      = 4;
  localparam int LAT    = 13;
  localparam int NB_MAX = 128;
  localparam int K_MAX  = 4;
  localparam int KW     = $clog2(K_MAX + 1);
  localparam logic [31:0] ID_VALUE = 32'h4657_4531;  // "FWE1"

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
  logic [31:0] r_w_base, r_w_len, r_act_base, r_res_base, r_job_seq, r_scratch;
  logic [7:0]  r_nb, r_act_nb;
  logic [15:0] r_groups;
  logic        r_act_sel;
  logic [KW-1:0] r_k;

  // ---------------- job state ----------------
  typedef enum logic [3:0] {S_IDLE, S_CHK1, S_CHK2, S_CHK3, S_ACT, S_ACT_END, S_DSTART, S_RUN} state_t;
  state_t st;

  logic [31:0] j_w_base, j_w_len, j_act_base, j_res_base, j_seq;
  logic [7:0]  j_nb, j_act_nb;
  logic [15:0] j_groups;
  logic        j_sel, j_load;
  logic [KW-1:0] j_k;
  logic [7:0]  h_nb [2];       // super-blocks last loaded into each activation half (0: none since reset)
  logic [KW-1:0] h_k [2];      // columns last loaded into each activation half (0: none since reset)
  logic [23:0] j_gn;           // groups * nb
  logic [34:0] j_wlen_exp;     // groups * 4 * nb * 136
  logic [32:0] j_w_end, j_res_end, j_act_end;   // region ends (exclusive), bytes
  logic [10:0] j_act_beats;    // per column: 8 * act_nb + ceil(act_nb / 8)
  logic [31:0] j_act_beats_total;  // j_k * j_act_beats
  logic        cfg_ok;

  logic        st_done, e_special, e_align, e_internal, e_axi, e_cfg, e_stray;
  logic [15:0] done_seq;
  logic [3:0]  phase;

  // control pulses from the register block
  logic ctrl_start, ctrl_load, ctrl_clear;

  // ---------------- read path ----------------
  logic        rd_cmd_valid, rd_cmd_ready, rd_ar_fire, rd_ar_first, rd_accept, rd_err_stray, rd_err_rlast;
  logic [31:0] rd_cmd_addr, rd_cmd_beats;
  logic [15:0] rd_inflight;
  logic [255:0] f_dout;
  logic        f_dvalid, f_pop, f_overflow;
  logic [1:0]  rd_q;   // 0: act command pending, 1: weight command pending, 2: all issued

  fwe_axi_rd #(.BURST(BURST), .DEPTH(RDEPTH)) u_rd (
    .clk(clk), .rst(rst),
    .cmd_valid(rd_cmd_valid), .cmd_addr(rd_cmd_addr), .cmd_beats(rd_cmd_beats), .cmd_ready(rd_cmd_ready),
    .araddr(m_axi_araddr), .arlen(m_axi_arlen), .arvalid(m_axi_arvalid), .arready(m_axi_arready),
    .rbeat(m_axi_rvalid), .rlast(m_axi_rlast), .accept(rd_accept), .err_stray(rd_err_stray),
    .err_rlast(rd_err_rlast), .pop(f_pop), .ar_fire(rd_ar_fire), .ar_first(rd_ar_first), .inflight(rd_inflight));

  fwe_rd_fifo #(.W(256), .DEPTH(RDEPTH)) u_fifo (
    .clk(clk), .rst(rst), .push(rd_accept), .din(m_axi_rdata), .pop(f_pop),
    .dout(f_dout), .dvalid(f_dvalid), .overflow(f_overflow));

  // ---------------- activation copy ----------------
  // The activation region holds j_k blobs back to back, column c's blob at ACT_BASE + c * blob_bytes
  // (docs/m2-kcolumn.md). a_cnt counts beats within the current blob, a_col is the current column; a blob is
  // its qs beats (paired into 512-bit act_buf entries) then its scale beats (one fp32 per cycle).
  logic [10:0]  a_cnt;           // activation beats consumed within the current blob
  logic [KW-1:0] a_col;          // column of the current blob
  logic [255:0] a_lo;
  logic         a_wr_en;
  logic [KW-1:0] a_wr_col;
  logic [8:0]   a_wr_addr;
  logic [511:0] a_wr_data;
  logic         sc_busy;
  logic [2:0]   sc_i;
  logic [7:0]   sc_idx;          // super-block index of the current scale
  logic [KW-1:0] sc_col;         // column of the blob being drained
  logic [255:0] sc_reg;
  logic         a_wd_en;
  logic [KW-1:0] a_wd_col;
  logic [6:0]   a_wd_addr;
  logic [31:0]  a_wd_data;
  wire  [10:0]  a_qs_beats = {j_act_nb, 3'd0};
  // registered flags keep wide compares out of the FIFO pop path
  logic         a_more;          // beats left in the job (any blob)
  logic         a_last_blob;     // a_col is the last column
  logic         a_in_qs;         // a_cnt < 8 * act_nb within the current blob
  wire          a_pop = (st == S_ACT) && f_dvalid && a_more && (a_in_qs || !sc_busy);

  // ---------------- weight stream ----------------
  logic [31:0]  w_total, w_cnt;  // weight beats in the job, accepted so far
  logic         w_more, w_last;  // w_cnt != w_total, w_cnt == w_total - 1 (registered)
  logic         w_tready;
  wire          w_open = (st == S_RUN) && w_more;
  wire          w_tvalid = w_open && f_dvalid;
  wire          w_fire = w_tvalid && w_tready;
  assign f_pop = a_pop || w_fire;

  // ---------------- engine ----------------
  logic        d_start, d_busy, d_done, d_special, d_align, d_internal;
  logic [31:0] res_tdata;
  logic        res_tvalid, res_tready, res_tlast;

  fwe_dot_top #(.R(R), .LAT(LAT), .FDEPTH(FDEPTH), .K_MAX(K_MAX)) u_dot (
    .clk(clk), .rst(rst),
    .s_axis_w_tdata(f_dout), .s_axis_w_tvalid(w_tvalid), .s_axis_w_tready(w_tready),
    .s_axis_w_tlast(w_last),
    .act_wr_en(a_wr_en), .act_wr_col(a_wr_col), .act_wr_buf(j_sel), .act_wr_addr(a_wr_addr),
    .act_wr_data(a_wr_data),
    .act_wd_en(a_wd_en), .act_wd_col(a_wd_col), .act_wd_buf(j_sel), .act_wd_addr(a_wd_addr),
    .act_wd_data(a_wd_data),
    .m_axis_res_tdata(res_tdata), .m_axis_res_tvalid(res_tvalid), .m_axis_res_tready(res_tready),
    .m_axis_res_tlast(res_tlast),
    .cfg_k(j_k), .cfg_nb(j_nb), .cfg_groups(j_groups), .cfg_act_sel(j_sel), .start(d_start),
    .busy(d_busy), .done(d_done), .err_special(d_special), .err_align(d_align), .err_internal(d_internal));

  // ---------------- result writer ----------------
  logic        wr_start, wr_done, wr_err, wr_err_stray;
  logic [31:0] wr_rows;

  fwe_axi_wr #(.WDEPTH(WDEPTH)) u_wr (
    .clk(clk), .rst(rst), .start(wr_start), .base(j_res_base),
    .s_tdata(res_tdata), .s_tvalid(res_tvalid), .s_tready(res_tready), .s_tlast(res_tlast),
    .awaddr(m_axi_awaddr), .awlen(m_axi_awlen), .awvalid(m_axi_awvalid), .awready(m_axi_awready),
    .wdata(m_axi_wdata), .wstrb(m_axi_wstrb), .wlast(m_axi_wlast), .wvalid(m_axi_wvalid), .wready(m_axi_wready),
    .bresp(m_axi_bresp), .bvalid(m_axi_bvalid),
    .done(wr_done), .err_resp(wr_err), .err_stray(wr_err_stray), .rows(wr_rows));

  // ---------------- job control ----------------
  logic d_done_seen;
  logic busy;
  // The core clears err_special/err_internal on its start and recomputes err_align three cycles later, so its
  // flags still show the previous job until d_arm[3]; collect them only from then on.
  logic [3:0] d_arm;
  logic       d_armed;
  assign busy = (st != S_IDLE);

  always_ff @(posedge clk) begin
    if (rst) begin
      st <= S_IDLE;
      st_done <= 1'b0;
      {e_special, e_align, e_internal, e_axi, e_cfg} <= '0;
      done_seq <= '0;
      e_stray <= 1'b0;
      rd_cmd_valid <= 1'b0;
      rd_q <= 2'd2;
      d_start <= 1'b0;
      wr_start <= 1'b0;
      a_wr_en <= 1'b0;
      a_wd_en <= 1'b0;
      sc_busy <= 1'b0;
      d_done_seen <= 1'b0;
      d_arm <= '0;
      d_armed <= 1'b0;
      h_nb[0] <= '0;
      h_nb[1] <= '0;
      h_k[0] <= '0;
      h_k[1] <= '0;
    end else begin
      d_start <= 1'b0;
      wr_start <= 1'b0;
      rd_cmd_valid <= 1'b0;
      a_wr_en <= 1'b0;
      a_wd_en <= 1'b0;
      d_arm <= {d_arm[2:0], d_start};
      if (d_arm[3]) d_armed <= 1'b1;

      if (ctrl_clear && st == S_IDLE) begin
        st_done <= 1'b0;
        {e_special, e_align, e_internal, e_axi, e_cfg} <= '0;
        e_stray <= 1'b0;
      end

      // sticky error collection while a job runs
      if (busy) begin
        if (d_armed) begin
          if (d_special) e_special <= 1'b1;
          if (d_align) e_align <= 1'b1;
          if (d_internal) e_internal <= 1'b1;
        end
        if (f_overflow || rd_err_rlast) e_internal <= 1'b1;
        if (wr_err || (rd_accept && m_axi_rresp != 2'b00)) e_axi <= 1'b1;
      end
      if (rd_err_stray || wr_err_stray) e_stray <= 1'b1;   // not cleared by START
      if (d_done) d_done_seen <= 1'b1;

      // read commands: activation first (if any), then weights, each once the reader is idle
      if (busy && !rd_cmd_valid && rd_cmd_ready && rd_q != 2'd2 && st != S_CHK1 && st != S_CHK2 && st != S_CHK3) begin
        rd_cmd_valid <= 1'b1;
        if (rd_q == 2'd0) begin
          rd_cmd_addr  <= j_act_base;
          rd_cmd_beats <= j_act_beats_total;
          rd_q <= 2'd1;
        end else begin
          rd_cmd_addr  <= j_w_base;
          rd_cmd_beats <= w_total;
          rd_q <= 2'd2;
        end
      end

      case (st)
        S_IDLE: begin
          if (ctrl_start) begin
            j_w_base   <= r_w_base;
            j_w_len    <= r_w_len;
            j_nb       <= r_nb;
            j_groups   <= r_groups;
            j_sel      <= r_act_sel;
            j_k        <= r_k;
            j_act_base <= r_act_base;
            j_act_nb   <= r_act_nb;
            j_res_base <= r_res_base;
            j_seq      <= r_job_seq;
            j_load     <= ctrl_load;
            st_done    <= 1'b0;
            {e_special, e_align, e_internal, e_axi, e_cfg} <= '0;
            d_done_seen <= 1'b0;
            d_armed <= 1'b0;
            st <= S_CHK1;
          end
        end
        S_CHK1: begin
          j_gn        <= 24'(j_groups) * 24'(j_nb);
          j_act_beats <= {j_act_nb, 3'd0} + 11'((j_act_nb + 8'd7) >> 3);
          w_total     <= {5'd0, j_w_len[31:5]};
          st <= S_CHK2;
        end
        S_CHK2: begin
          j_wlen_exp <= 35'(j_gn) * 35'd544;
          j_w_end    <= 33'(j_w_base) + 33'(j_w_len);
          // rows * K floats of 4 bytes; an odd groups*K count ends in a half-written beat, padded to 32 bytes
          j_res_end  <= 33'(j_res_base) + 33'({j_groups, 4'd0}) * 33'(j_k)
                        + ((j_groups[0] && j_k[0]) ? 33'd16 : 33'd0);
          j_act_beats_total <= 32'(j_act_beats) * 32'(j_k);
          // column c's blob sits at ACT_BASE + c * blob_bytes, blob_bytes = act_beats * 32
          j_act_end  <= 33'(j_act_base) + 33'({j_act_beats, 5'd0}) * 33'(j_k);
          st <= S_CHK3;
        end
        S_CHK3: begin
          logic ok;
          ok = (j_nb != 0) && (j_nb <= 8'(NB_MAX)) && (j_groups != 0)
               && (j_k != '0) && (j_k <= KW'(K_MAX))
               && (j_w_base[11:0] == 12'd0) && (35'(j_w_len) == j_wlen_exp)
               && (j_w_end <= 33'h0_8000_0000)
               && (j_res_base[11:0] == 12'd0)
               && (j_res_end <= 33'h0_8000_0000)
               // the result region must not overlap the weights it is computed from (the writer runs while
               // weight reads are still issued, with no ordering between AR and AW)
               && !((j_res_end > 33'(j_w_base)) && (j_w_end > 33'(j_res_base)));
          // the dot core reads NB activation blocks in every column: the copy, or the resident half, must
          // cover all of them for all j_k columns (a half loaded with fewer columns has stale data beyond)
          if (j_load)
            ok = ok && (j_act_base[4:0] == 5'd0) && (j_act_nb >= j_nb) && (j_act_nb <= 8'(NB_MAX))
                    && (j_act_end <= 33'h0_8000_0000)
                    && !((j_res_end > 33'(j_act_base)) && (j_act_end > 33'(j_res_base)));
          else
            ok = ok && (h_nb[j_sel] >= j_nb) && (h_k[j_sel] >= j_k);
          if (!ok) begin
            e_cfg <= 1'b1;
            st_done <= 1'b1;
            done_seq <= j_seq[15:0];
            st <= S_IDLE;
          end else begin
            if (j_load) begin
              h_nb[j_sel] <= j_act_nb;
              h_k[j_sel]  <= j_k;
            end
            rd_q <= j_load ? 2'd0 : 2'd1;
            wr_start <= 1'b1;
            a_cnt <= '0;
            a_col <= '0;
            w_cnt <= '0;
            w_more <= 1'b1;                      // w_total >= 17 for any accepted job
            w_last <= (w_total == 32'd1);
            a_more <= 1'b1;
            a_last_blob <= (j_k == KW'(1));
            a_in_qs <= 1'b1;
            sc_busy <= 1'b0;
            st <= j_load ? S_ACT : S_DSTART;
          end
        end
        S_ACT: begin
          if (a_pop) begin
            // blob boundary: the last beat of a column's blob moves to the next column (or ends the copy)
            if (a_cnt + 11'd1 == j_act_beats) begin
              a_cnt <= '0;
              a_col <= a_col + 1'b1;
              a_more <= !a_last_blob;
              a_last_blob <= (a_col + 1'b1 == j_k - 1);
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
            if (sc_i == 3'd7 || (sc_idx + 8'(sc_i) + 8'd1) >= j_act_nb) sc_busy <= 1'b0;
          end
          if (!a_more && !sc_busy) st <= S_ACT_END;
        end
        S_ACT_END: st <= S_DSTART;   // last act_buf write lands
        S_DSTART: begin
          d_start <= 1'b1;
          st <= S_RUN;
        end
        S_RUN: begin
          if (w_fire) begin
            w_cnt  <= w_cnt + 32'd1;
            w_more <= !w_last;
            w_last <= (w_cnt + 32'd2 == w_total);
          end
          if ((d_done_seen || d_done) && wr_done && !d_start) begin
            st_done  <= 1'b1;
            done_seq <= j_seq[15:0];
            st <= S_IDLE;
          end
        end
        default: st <= S_IDLE;
      endcase
    end
  end

  // The scale index: (a_cnt - 8 * act_nb) is the scale beat number, at most 15, so 8 bits are enough.
  // a_cnt and a_qs_beats fit 11 bits; their low 8 bits give the difference modulo 256, which is exact here.

  always_comb begin
    case (st)
      S_ACT, S_ACT_END:  phase = 4'd1;
      S_DSTART, S_RUN:   phase = (w_more || st == S_DSTART) ? 4'd2 : 4'd3;
      S_CHK1, S_CHK2, S_CHK3: phase = 4'd0;
      default:           phase = 4'd0;
    endcase
  end

  // ---------------- counters ----------------
  logic [31:0] c_total, c_act, c_w, c_beats, c_stall_ddr, c_stall_out, c_lat, c_drain;
  logic [15:0] c_outst;
  logic [63:0] c_free;
  logic        a_ar_seen, w_rx_seen, w_cyc_on, lat_on;
  logic [31:0] rx_cnt;    // R beats received in this job

  always_ff @(posedge clk) begin
    if (rst) begin
      c_free <= '0;
    end else begin
      c_free <= c_free + 64'd1;
    end
    if (rst || (st == S_IDLE && ctrl_start)) begin
      c_total <= '0; c_act <= '0; c_w <= '0; c_beats <= '0; c_stall_ddr <= '0; c_stall_out <= '0;
      c_lat <= '0; c_drain <= '0; c_outst <= '0;
      a_ar_seen <= 1'b0; w_rx_seen <= 1'b0; w_cyc_on <= 1'b0; lat_on <= 1'b0; rx_cnt <= '0;
    end else if (busy) begin
      c_total <= c_total + 1;
      if (st == S_ACT || st == S_ACT_END) c_act <= c_act + 1;
      if (rd_accept) rx_cnt <= rx_cnt + 1;
      // the weight command is the second one when LOAD_ACT is set
      if (rd_ar_first) begin
        if (j_load && !a_ar_seen) a_ar_seen <= 1'b1;
        else begin
          w_cyc_on  <= 1'b1;
          lat_on    <= 1'b1;
        end
      end
      if (lat_on) begin
        if (rd_accept && rx_cnt == (j_load ? j_act_beats_total : 32'd0)) lat_on <= 1'b0;
        else c_lat <= c_lat + 1;
      end
      if (w_cyc_on) c_w <= c_w + 1;
      if (w_fire) begin
        c_beats <= c_beats + 1;
        w_rx_seen <= 1'b1;
        if (w_last) w_cyc_on <= 1'b0;
      end
      if (st == S_RUN && w_more && w_rx_seen) begin
        if (!f_dvalid) c_stall_ddr <= c_stall_ddr + 1;   // also counts cycles where both sides wait
        if (f_dvalid && !w_tready) c_stall_out <= c_stall_out + 1;
      end
      if (st == S_RUN && !w_more) c_drain <= c_drain + 1;
      if (rd_inflight > c_outst) c_outst <= rd_inflight;
    end
  end

  // ---------------- AXI4-Lite slave ----------------
  logic        aw_got, w_got;
  logic [10:0] aw_word;
  logic [31:0] w_data;
  logic        rd_pend;
  logic [10:0] ar_word;
  logic [31:0] free_hi_latch;

  // Ready only out of reset: the AXI-Lite SmartConnect is in another reset domain (XDMA), so a request that
  // arrives while this block is held in reset must wait, not be accepted and lost.
  assign s_axil_awready = !rst && !aw_got;
  assign s_axil_wready  = !rst && !w_got;
  assign s_axil_bresp   = 2'b00;
  assign s_axil_rresp   = 2'b00;
  assign s_axil_arready = !rst && !rd_pend && !s_axil_rvalid;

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
      r_w_base <= '0; r_w_len <= '0; r_nb <= '0; r_groups <= '0; r_act_sel <= 1'b0; r_act_base <= '0;
      r_act_nb <= '0; r_res_base <= '0; r_job_seq <= '0; r_scratch <= '0; r_k <= KW'(1);
      free_hi_latch <= '0;
    end else begin
      ctrl_start <= 1'b0;
      ctrl_clear <= 1'b0;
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
          // PARAMS2: [7:0] K_MAX
          11'h00F: s_axil_rdata <= {24'd0, 8'(K_MAX)};
          11'h010: s_axil_rdata <= c_total;
          11'h011: s_axil_rdata <= c_act;
          11'h012: s_axil_rdata <= c_w;
          11'h013: s_axil_rdata <= c_beats;
          11'h014: s_axil_rdata <= c_stall_ddr;
          11'h015: s_axil_rdata <= c_stall_out;
          11'h016: s_axil_rdata <= c_lat;
          11'h017: s_axil_rdata <= 32'(c_outst);
          11'h018: s_axil_rdata <= wr_rows;
          11'h019: s_axil_rdata <= c_drain;
          11'h01C: begin
            s_axil_rdata  <= c_free[31:0];
            free_hi_latch <= c_free[63:32];
          end
          11'h01D: s_axil_rdata <= free_hi_latch;
          default: s_axil_rdata <= 32'd0;
        endcase
      end
    end
  end

  initial begin
    if (WDEPTH < 16) $fatal(1, "fwe_axi_top: WDEPTH must be >= 16");
  end

endmodule
