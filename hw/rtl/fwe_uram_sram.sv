// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_uram_sram: 2.00 MiB (64 x URAM288, 65,536 x 256-bit) true-dual-port AXI4-MM slave running on the
// single shared 333.25 MHz MIG ui_clk domain.
//
// Architecture:
//   - Port A (`s_axi_a`): connected to PCIe BAR4 (`xdma_0/M_AXI_BYPASS` via `axi_smc_byp`) so an NVMe drive
//     on CPU PEG60 (`0000:02:00.0`) or host write-combining MMIO can stream 4-row-interleaved `IQ4_XS` expert
//     shards directly into on-chip UltraRAM with zero DDR4/MIG bus contention and ~20 ns BRESP turnaround.
//   - Port B (`s_axi_b`): connected to `axi_smc/M01_AXI` at `0x8000_0000..0x801F_FFFF` so `fwe_0/m_axi` reads
//     streamed expert weights / activations / descriptors (and writes float results) at 1.000 beat/cycle
//     (10.66 GB/s) simultaneously while Port A fills the next ping-pong slot.
//   - Storage is partitioned into 4 explicit 512 KiB banks (16,384 x 256-bit = 16 x URAM288 = one clock-region
//     column each) with registered request fanout (`s0_*`) and registered per-bank + 4:1 output mux (`s4_*`,
//     `s5_*`) around `READ_LATENCY = 3` UltraRAM cascades so vertical die routing closes 333.25 MHz (3.00 ns)
//     with comfortable setup margin.

module fwe_uram_sync_fifo #(
    parameter int W     = 24,
    parameter int DEPTH = 32
) (
    input  logic         clk,
    input  logic         rst,
    output logic         ready,
    input  logic         push,
    input  logic [W-1:0] din,
    output logic         dvalid,
    output logic [W-1:0] dout,
    input  logic         pop
);
  localparam int AW = $clog2(DEPTH);

  initial begin
    if (DEPTH < 2 || (DEPTH & (DEPTH - 1)) != 0)
      $fatal(1, "fwe_uram_sync_fifo: DEPTH must be a power of two >= 2");
  end

  logic [W-1:0] mem [DEPTH];
  logic [AW:0]  wp, rp;

  wire mem_empty = (wp == rp);
  wire mem_full  = (wp[AW] != rp[AW]) && (wp[AW-1:0] == rp[AW-1:0]);
  assign ready   = !rst && !mem_full;

  wire do_push = push && ready;
  wire do_pop  = pop && dvalid;
  wire load    = !mem_empty && (!dvalid || do_pop);

  always_ff @(posedge clk) begin
    if (do_push) mem[wp[AW-1:0]] <= din;
    if (load)    dout <= mem[rp[AW-1:0]];
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      wp     <= '0;
      rp     <= '0;
      dvalid <= 1'b0;
    end else begin
      if (do_push) wp <= wp + 1'b1;
      if (load)    rp <= rp + 1'b1;
      if (load)    dvalid <= 1'b1;
      else if (do_pop) dvalid <= 1'b0;
    end
  end
endmodule

module fwe_uram_port_ctrl #(
    parameter int AW_DEPTH = 32,
    parameter int W_DEPTH  = 64,
    parameter int AR_DEPTH = 32,
    parameter int R_DEPTH  = 64,
    parameter int B_MAX    = 32
) (
    input  logic         clk,
    input  logic         rst,
    // AXI4 slave interface (256-bit data, 21-bit byte address = 2.00 MiB, ID_WIDTH = 0, INCR bursts)
    input  logic [20:0]  s_axi_awaddr,
    input  logic [7:0]   s_axi_awlen,
    input  logic [2:0]   s_axi_awsize,
    input  logic [1:0]   s_axi_awburst,
    input  logic         s_axi_awvalid,
    output logic         s_axi_awready,
    input  logic [255:0] s_axi_wdata,
    input  logic [31:0]  s_axi_wstrb,
    input  logic         s_axi_wlast,
    input  logic         s_axi_wvalid,
    output logic         s_axi_wready,
    output logic [1:0]   s_axi_bresp,
    output logic         s_axi_bvalid,
    input  logic         s_axi_bready,
    input  logic [20:0]  s_axi_araddr,
    input  logic [7:0]   s_axi_arlen,
    input  logic [2:0]   s_axi_arsize,
    input  logic [1:0]   s_axi_arburst,
    input  logic         s_axi_arvalid,
    output logic         s_axi_arready,
    output logic [255:0] s_axi_rdata,
    output logic [1:0]   s_axi_rresp,
    output logic         s_axi_rlast,
    output logic         s_axi_rvalid,
    input  logic         s_axi_rready,
    // Registered command fanout to the 4 x 512 KiB URAM banks
    output logic [13:0]  bank_addr  [4],
    output logic [255:0] bank_wdata [4],
    output logic [31:0]  bank_we    [4],
    input  logic [255:0] bank_rdata [4]
);
  // Unused AXI burst-type / size qualifiers (SmartConnect guarantees 256-bit INCR)
  wire _unused_ok = &{1'b0, s_axi_awaddr[4:0], s_axi_awsize, s_axi_awburst,
                            s_axi_araddr[4:0], s_axi_arsize, s_axi_arburst};

  // ---- Write command + data FIFOs ----
  logic        aw_dvalid, aw_pop;
  logic [23:0] aw_dout;
  fwe_uram_sync_fifo #(.W(24), .DEPTH(AW_DEPTH)) u_aw_fifo (
      .clk(clk), .rst(rst),
      .ready(s_axi_awready), .push(s_axi_awvalid), .din({s_axi_awaddr[20:5], s_axi_awlen}),
      .dvalid(aw_dvalid), .dout(aw_dout), .pop(aw_pop)
  );

  logic         w_dvalid, w_pop;
  logic [288:0] w_dout;
  fwe_uram_sync_fifo #(.W(289), .DEPTH(W_DEPTH)) u_w_fifo (
      .clk(clk), .rst(rst),
      .ready(s_axi_wready), .push(s_axi_wvalid), .din({s_axi_wlast, s_axi_wstrb, s_axi_wdata}),
      .dvalid(w_dvalid), .dout(w_dout), .pop(w_pop)
  );
  wire         w_head_last  = w_dout[288];
  wire [31:0]  w_head_strb  = w_dout[287:256];
  wire [255:0] w_head_data  = w_dout[255:0];
  wire         _unused_wlast = w_head_last;

  // ---- Read command + data FIFOs ----
  logic        ar_dvalid, ar_pop;
  logic [23:0] ar_dout;
  fwe_uram_sync_fifo #(.W(24), .DEPTH(AR_DEPTH)) u_ar_fifo (
      .clk(clk), .rst(rst),
      .ready(s_axi_arready), .push(s_axi_arvalid), .din({s_axi_araddr[20:5], s_axi_arlen}),
      .dvalid(ar_dvalid), .dout(ar_dout), .pop(ar_pop)
  );

  localparam int RCW = $clog2(R_DEPTH + 16) + 1;
  logic [RCW-1:0] r_used;
  logic           r_fifo_push;
  logic [256:0]   r_fifo_din, r_fifo_dout;
  logic           r_fifo_dvalid, r_fifo_overflow;
  wire            r_pop = s_axi_rvalid && s_axi_rready;

  fwe_rd_fifo #(.W(257), .DEPTH(R_DEPTH)) u_r_fifo (
      .clk(clk), .rst(rst),
      .push(r_fifo_push), .din(r_fifo_din),
      .pop(r_pop), .dout(r_fifo_dout), .dvalid(r_fifo_dvalid),
      .overflow(r_fifo_overflow)
  );
  wire _unused_ovf  = r_fifo_overflow;
  assign s_axi_rvalid = r_fifo_dvalid;
  assign s_axi_rdata  = r_fifo_dout[255:0];
  assign s_axi_rlast  = r_fifo_dout[256];
  assign s_axi_rresp  = 2'b00;

  // ---- B-channel response accounting (1-cycle commit delay so URAM cell updates before BVALID) ----
  localparam int BCW = $clog2(B_MAX + 2) + 1;
  logic [BCW-1:0] b_cnt;
  logic           wr_commit_q;
  wire            b_dec  = s_axi_bvalid && s_axi_bready;
  wire            b_full = ((b_cnt + BCW'(wr_commit_q)) >= BCW'(B_MAX));
  assign s_axi_bvalid    = (b_cnt != '0);
  assign s_axi_bresp     = 2'b00;

  // ---- Zero-bubble burst trackers + round-robin read/write arbiter ----
  logic        wr_active;
  logic [15:0] wr_addr_q;
  logic [7:0]  wr_rem_q;

  logic        rd_active;
  logic [15:0] rd_addr_q;
  logic [7:0]  rd_rem_q;

  logic        last_was_wr;

  wire [15:0] aw_head_addr = aw_dout[23:8];
  wire [7:0]  aw_head_len  = aw_dout[7:0];
  wire        wr_have_cmd  = wr_active || aw_dvalid;
  wire [15:0] wr_cur_addr  = wr_active ? wr_addr_q : aw_head_addr;
  wire [7:0]  wr_cur_rem   = wr_active ? wr_rem_q  : aw_head_len;
  wire        wr_is_last   = (wr_cur_rem == 8'd0);
  wire        wr_can_issue = !rst && wr_have_cmd && w_dvalid && !(wr_is_last && b_full);

  wire [15:0] ar_head_addr = ar_dout[23:8];
  wire [7:0]  ar_head_len  = ar_dout[7:0];
  wire        rd_have_cmd  = rd_active || ar_dvalid;
  wire [15:0] rd_cur_addr  = rd_active ? rd_addr_q : ar_head_addr;
  wire [7:0]  rd_cur_rem   = rd_active ? rd_rem_q  : ar_head_len;
  wire        rd_is_last   = (rd_cur_rem == 8'd0);
  wire        rd_can_issue = !rst && rd_have_cmd && (r_used < RCW'(R_DEPTH));

  wire wr_issue = wr_can_issue && (!rd_can_issue || !last_was_wr);
  wire rd_issue = rd_can_issue && (!wr_can_issue ||  last_was_wr);

  assign aw_pop = wr_issue && !wr_active;
  assign w_pop  = wr_issue;
  assign ar_pop = rd_issue && !rd_active;

  wire [15:0] req_addr = wr_issue ? wr_cur_addr : rd_cur_addr;
  wire [1:0]  req_bank = req_addr[15:14];
  wire [13:0] req_row  = req_addr[13:0];

  // ---- Stage 0: per-bank registered request fanout ----
  (* max_fanout = 16 *) logic [13:0]  s0_addr  [4];
  logic [255:0]                       s0_wdata [4];
  (* max_fanout = 16 *) logic [31:0]  s0_we    [4];

  always_comb begin
    for (int b = 0; b < 4; b++) begin
      bank_addr[b]  = s0_addr[b];
      bank_wdata[b] = s0_wdata[b];
      bank_we[b]    = s0_we[b];
    end
  end

  // ---- Read alignment shift pipeline matching READ_LATENCY = 3 inside each 512 KiB URAM bank ----
  // Edge e0 (rd_issue): s0_addr <= req_row, v_pipe[0] <= 1
  // Edge e1: URAM samples s0_addr (cycle 1 of 3); v_pipe[1] <= v_pipe[0]
  // Edge e2: URAM internal reg    (cycle 2 of 3); v_pipe[2] <= v_pipe[1]
  // Edge e3: URAM drives dout     (cycle 3 of 3); v_pipe[3] <= v_pipe[2]
  // Edge e4: s4_rdata[b] captures bank_rdata[b];  v_pipe[4] <= v_pipe[3]
  // Edge e5: s5_rdata muxes s4_rdata[b_pipe[4]] and pushes into u_r_fifo
  logic        v_pipe [5];
  logic [1:0]  b_pipe [5];
  logic        l_pipe [5];
  logic [255:0] s4_rdata [4];
  logic         s5_valid;
  logic         s5_last;
  logic [255:0] s5_rdata;

  assign r_fifo_push = s5_valid;
  assign r_fifo_din  = {s5_last, s5_rdata};

  always_ff @(posedge clk) begin
    for (int b = 0; b < 4; b++) begin
      if (wr_issue || rd_issue) begin
        s0_addr[b] <= req_row;
      end
      if (wr_issue && (req_bank == 2'(b))) begin
        s0_wdata[b] <= w_head_data;
      end
      s4_rdata[b] <= bank_rdata[b];
    end
    s5_rdata <= s4_rdata[b_pipe[4]];
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      wr_active   <= 1'b0;
      wr_addr_q   <= '0;
      wr_rem_q    <= '0;
      rd_active   <= 1'b0;
      rd_addr_q   <= '0;
      rd_rem_q    <= '0;
      last_was_wr <= 1'b0;
      wr_commit_q <= 1'b0;
      b_cnt       <= '0;
      r_used      <= '0;
      for (int b = 0; b < 4; b++) s0_we[b] <= '0;
      for (int i = 0; i < 5; i++) begin
        v_pipe[i] <= 1'b0;
        b_pipe[i] <= '0;
        l_pipe[i] <= 1'b0;
      end
      s5_valid <= 1'b0;
      s5_last  <= 1'b0;
    end else begin
      if (wr_issue) last_was_wr <= 1'b1;
      else if (rd_issue) last_was_wr <= 1'b0;

      for (int b = 0; b < 4; b++) begin
        s0_we[b] <= (wr_issue && (req_bank == 2'(b))) ? w_head_strb : 32'd0;
      end

      if (wr_issue) begin
        if (!wr_active) begin
          if (!wr_is_last) begin
            wr_active <= 1'b1;
            wr_addr_q <= aw_head_addr + 16'd1;
            wr_rem_q  <= aw_head_len - 8'd1;
          end
        end else begin
          if (wr_is_last) begin
            wr_active <= 1'b0;
          end else begin
            wr_addr_q <= wr_addr_q + 16'd1;
            wr_rem_q  <= wr_rem_q - 8'd1;
          end
        end
      end

      if (rd_issue) begin
        if (!rd_active) begin
          if (!rd_is_last) begin
            rd_active <= 1'b1;
            rd_addr_q <= ar_head_addr + 16'd1;
            rd_rem_q  <= ar_head_len - 8'd1;
          end
        end else begin
          if (rd_is_last) begin
            rd_active <= 1'b0;
          end else begin
            rd_addr_q <= rd_addr_q + 16'd1;
            rd_rem_q  <= rd_rem_q - 8'd1;
          end
        end
      end

      wr_commit_q <= wr_issue && wr_is_last;
      b_cnt       <= b_cnt + (wr_commit_q ? BCW'(1) : BCW'(0)) - (b_dec ? BCW'(1) : BCW'(0));
      r_used      <= r_used + (rd_issue ? RCW'(1) : RCW'(0)) - (r_pop ? RCW'(1) : RCW'(0));

      v_pipe[0] <= rd_issue;
      b_pipe[0] <= req_bank;
      l_pipe[0] <= rd_is_last;
      for (int i = 1; i < 5; i++) begin
        v_pipe[i] <= v_pipe[i - 1];
        b_pipe[i] <= b_pipe[i - 1];
        l_pipe[i] <= l_pipe[i - 1];
      end
      s5_valid <= v_pipe[4];
      s5_last  <= l_pipe[4];
    end
  end
endmodule

module fwe_uram_bank_512k (
    input  logic         clk,
    input  logic         rst,
    input  logic [13:0]  addra,
    input  logic [255:0] dina,
    input  logic [31:0]  wea,
    output logic [255:0] douta,
    input  logic [13:0]  addrb,
    input  logic [255:0] dinb,
    input  logic [31:0]  web,
    output logic [255:0] doutb
);
`ifdef VERILATOR
  // Cycle-exact 3-stage behavioral model of `xpm_memory_tdpram` (`READ_LATENCY = 3`, `no_change`,
  // common-clock UltraRAM Port-A-then-Port-B internal execution order per UG573).
  logic [255:0] mem [16384];
  logic [255:0] pa1, pa2, pb1, pb2;
  wire          _unused_rst = rst;

  always_ff @(posedge clk) begin
    logic [255:0] word_a, word_b;
    word_a = mem[addra];
    if (|wea) begin
      for (int i = 0; i < 32; i++) begin
        if (wea[i]) word_a[8*i +: 8] = dina[8*i +: 8];
      end
      mem[addra] <= word_a;
    end else begin
      pa1 <= word_a;
    end

    word_b = (addrb == addra && (|wea)) ? word_a : mem[addrb];
    if (|web) begin
      for (int i = 0; i < 32; i++) begin
        if (web[i]) word_b[8*i +: 8] = dinb[8*i +: 8];
      end
      mem[addrb] <= word_b;
    end else begin
      pb1 <= word_b;
    end

    pa2   <= pa1;
    douta <= pa2;
    pb2   <= pb1;
    doutb <= pb2;
  end
`else
  xpm_memory_tdpram #(
      .ADDR_WIDTH_A(14),
      .ADDR_WIDTH_B(14),
      .AUTO_SLEEP_TIME(0),
      .BYTE_WRITE_WIDTH_A(8),
      .BYTE_WRITE_WIDTH_B(8),
      .CASCADE_HEIGHT(0),
      .CLOCKING_MODE("common_clock"),
      .ECC_BIT_RANGE("7:0"),
      .ECC_MODE("no_ecc"),
      .ECC_TYPE("none"),
      .IGNORE_INIT_SYNTH(0),
      .MEMORY_INIT_FILE("none"),
      .MEMORY_INIT_PARAM("0"),
      .MEMORY_OPTIMIZATION("true"),
      .MEMORY_PRIMITIVE("ultra"),
      .MEMORY_SIZE(4194304),
      .MESSAGE_CONTROL(0),
      .READ_DATA_WIDTH_A(256),
      .READ_DATA_WIDTH_B(256),
      .READ_LATENCY_A(3),
      .READ_LATENCY_B(3),
      .READ_RESET_VALUE_A("0"),
      .READ_RESET_VALUE_B("0"),
      .RST_MODE_A("SYNC"),
      .RST_MODE_B("SYNC"),
      .SIM_ASSERT_CHK(0),
      .USE_EMBEDDED_CONSTRAINT(0),
      .USE_MEM_INIT(0),
      .USE_MEM_INIT_MMI(0),
      .WAKEUP_TIME("disable_sleep"),
      .WRITE_DATA_WIDTH_A(256),
      .WRITE_DATA_WIDTH_B(256),
      .WRITE_MODE_A("no_change"),
      .WRITE_MODE_B("no_change"),
      .WRITE_PROTECT(1)
  ) u_xpm_uram (
      .dbiterra(),
      .dbiterrb(),
      .douta(douta),
      .doutb(doutb),
      .sbiterra(),
      .sbiterrb(),
      .addra(addra),
      .addrb(addrb),
      .clka(clk),
      .clkb(clk),
      .dina(dina),
      .dinb(dinb),
      .ena(1'b1),
      .enb(1'b1),
      .injectdbiterra(1'b0),
      .injectdbiterrb(1'b0),
      .injectsbiterra(1'b0),
      .injectsbiterrb(1'b0),
      .regcea(1'b1),
      .regceb(1'b1),
      .rsta(rst),
      .rstb(rst),
      .sleep(1'b0),
      .wea(wea),
      .web(web)
  );
`endif
endmodule

module fwe_uram_sram (
    input  logic         clk,
    input  logic         rst,
    // Port A: PCIe BAR4 / NVMe P2P side
    input  logic [20:0]  s_axi_a_awaddr,
    input  logic [7:0]   s_axi_a_awlen,
    input  logic [2:0]   s_axi_a_awsize,
    input  logic [1:0]   s_axi_a_awburst,
    input  logic         s_axi_a_awvalid,
    output logic         s_axi_a_awready,
    input  logic [255:0] s_axi_a_wdata,
    input  logic [31:0]  s_axi_a_wstrb,
    input  logic         s_axi_a_wlast,
    input  logic         s_axi_a_wvalid,
    output logic         s_axi_a_wready,
    output logic [1:0]   s_axi_a_bresp,
    output logic         s_axi_a_bvalid,
    input  logic         s_axi_a_bready,
    input  logic [20:0]  s_axi_a_araddr,
    input  logic [7:0]   s_axi_a_arlen,
    input  logic [2:0]   s_axi_a_arsize,
    input  logic [1:0]   s_axi_a_arburst,
    input  logic         s_axi_a_arvalid,
    output logic         s_axi_a_arready,
    output logic [255:0] s_axi_a_rdata,
    output logic [1:0]   s_axi_a_rresp,
    output logic         s_axi_a_rlast,
    output logic         s_axi_a_rvalid,
    input  logic         s_axi_a_rready,
    // Port B: FWE1 engine + XDMA M_AXI side (mapped at 0x8000_0000..0x801F_FFFF)
    input  logic [20:0]  s_axi_b_awaddr,
    input  logic [7:0]   s_axi_b_awlen,
    input  logic [2:0]   s_axi_b_awsize,
    input  logic [1:0]   s_axi_b_awburst,
    input  logic         s_axi_b_awvalid,
    output logic         s_axi_b_awready,
    input  logic [255:0] s_axi_b_wdata,
    input  logic [31:0]  s_axi_b_wstrb,
    input  logic         s_axi_b_wlast,
    input  logic         s_axi_b_wvalid,
    output logic         s_axi_b_wready,
    output logic [1:0]   s_axi_b_bresp,
    output logic         s_axi_b_bvalid,
    input  logic         s_axi_b_bready,
    input  logic [20:0]  s_axi_b_araddr,
    input  logic [7:0]   s_axi_b_arlen,
    input  logic [2:0]   s_axi_b_arsize,
    input  logic [1:0]   s_axi_b_arburst,
    input  logic         s_axi_b_arvalid,
    output logic         s_axi_b_arready,
    output logic [255:0] s_axi_b_rdata,
    output logic [1:0]   s_axi_b_rresp,
    output logic         s_axi_b_rlast,
    output logic         s_axi_b_rvalid,
    input  logic         s_axi_b_rready
);
  logic [13:0]  addra [4], addrb [4];
  logic [255:0] dina  [4], dinb  [4];
  logic [31:0]  wea   [4], web   [4];
  logic [255:0] douta [4], doutb [4];

  fwe_uram_port_ctrl u_port_a (
      .clk(clk), .rst(rst),
      .s_axi_awaddr(s_axi_a_awaddr), .s_axi_awlen(s_axi_a_awlen),
      .s_axi_awsize(s_axi_a_awsize), .s_axi_awburst(s_axi_a_awburst),
      .s_axi_awvalid(s_axi_a_awvalid), .s_axi_awready(s_axi_a_awready),
      .s_axi_wdata(s_axi_a_wdata), .s_axi_wstrb(s_axi_a_wstrb),
      .s_axi_wlast(s_axi_a_wlast), .s_axi_wvalid(s_axi_a_wvalid), .s_axi_wready(s_axi_a_wready),
      .s_axi_bresp(s_axi_a_bresp), .s_axi_bvalid(s_axi_a_bvalid), .s_axi_bready(s_axi_a_bready),
      .s_axi_araddr(s_axi_a_araddr), .s_axi_arlen(s_axi_a_arlen),
      .s_axi_arsize(s_axi_a_arsize), .s_axi_arburst(s_axi_a_arburst),
      .s_axi_arvalid(s_axi_a_arvalid), .s_axi_arready(s_axi_a_arready),
      .s_axi_rdata(s_axi_a_rdata), .s_axi_rresp(s_axi_a_rresp),
      .s_axi_rlast(s_axi_a_rlast), .s_axi_rvalid(s_axi_a_rvalid), .s_axi_rready(s_axi_a_rready),
      .bank_addr(addra), .bank_wdata(dina), .bank_we(wea), .bank_rdata(douta)
  );

  fwe_uram_port_ctrl u_port_b (
      .clk(clk), .rst(rst),
      .s_axi_awaddr(s_axi_b_awaddr), .s_axi_awlen(s_axi_b_awlen),
      .s_axi_awsize(s_axi_b_awsize), .s_axi_awburst(s_axi_b_awburst),
      .s_axi_awvalid(s_axi_b_awvalid), .s_axi_awready(s_axi_b_awready),
      .s_axi_wdata(s_axi_b_wdata), .s_axi_wstrb(s_axi_b_wstrb),
      .s_axi_wlast(s_axi_b_wlast), .s_axi_wvalid(s_axi_b_wvalid), .s_axi_wready(s_axi_b_wready),
      .s_axi_bresp(s_axi_b_bresp), .s_axi_bvalid(s_axi_b_bvalid), .s_axi_bready(s_axi_b_bready),
      .s_axi_araddr(s_axi_b_araddr), .s_axi_arlen(s_axi_b_arlen),
      .s_axi_arsize(s_axi_b_arsize), .s_axi_arburst(s_axi_b_arburst),
      .s_axi_arvalid(s_axi_b_arvalid), .s_axi_arready(s_axi_b_arready),
      .s_axi_rdata(s_axi_b_rdata), .s_axi_rresp(s_axi_b_rresp),
      .s_axi_rlast(s_axi_b_rlast), .s_axi_rvalid(s_axi_b_rvalid), .s_axi_rready(s_axi_b_rready),
      .bank_addr(addrb), .bank_wdata(dinb), .bank_we(web), .bank_rdata(doutb)
  );

  genvar g;
  generate
    for (g = 0; g < 4; g++) begin : g_bank
      fwe_uram_bank_512k u_bank (
          .clk(clk), .rst(rst),
          .addra(addra[g]), .dina(dina[g]), .wea(wea[g]), .douta(douta[g]),
          .addrb(addrb[g]), .dinb(dinb[g]), .web(web[g]), .doutb(doutb[g])
      );
    end
  endgenerate
endmodule
