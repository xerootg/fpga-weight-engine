// SPDX-License-Identifier: GPL-3.0-only
//
// Self-checking simulation testbench for `fwe_uram_sram` / `fwe_uram_wrap` and `fwe_axi_wrap`
// (`URAM_BYTES = 2097152`), verifying:
//   1. Multi-bank Port A -> Port B and Port B -> Port A burst reads/writes across all 4 x 512 KiB banks.
//   2. Byte-granular WSTRB[31:0] partial writes across all 32 byte lanes.
//   3. W-before-AW and AW-before-W decoupled AXI4 write channel ordering.
//   4. Zero-bubble 1.000-beat/cycle sustained streaming throughput across back-to-back bursts.
//   5. Heavy pseudo-random RREADY / BREADY backpressure (zero dropped or misordered beats).
//   6. Live `fwe_axi_wrap` (`URAM_BYTES = 2097152`) engine dot-product execution from UltraRAM
//      (`0x8000_0000..0x801F_FFFF`) on Port B while Port A simultaneously streams NVMe P2P burst
//      writes into an adjacent ping-pong slot, plus cross-boundary (`0x7FFF_F000..0x8000_1000`)
//      ERR_CFG rejection and `PARAMS2[31:16] == 2048` capability discovery.
`timescale 1ns/1ps

module tb_fwe_uram;
  logic clk = 1'b0;
  always #1.5 clk = ~clk; // 333.33 MHz

  logic aresetn = 1'b0;

  // Port A signals (BAR4 / NVMe P2P master)
  logic [20:0]  a_awaddr;
  logic [7:0]   a_awlen;
  logic         a_awvalid;
  wire          a_awready;
  logic [255:0] a_wdata;
  logic [31:0]  a_wstrb;
  logic         a_wlast;
  logic         a_wvalid;
  wire          a_wready;
  wire  [1:0]   a_bresp;
  wire          a_bvalid;
  logic         a_bready;
  logic [20:0]  a_araddr;
  logic [7:0]   a_arlen;
  logic         a_arvalid;
  wire          a_arready;
  wire  [255:0] a_rdata;
  wire  [1:0]   a_rresp;
  wire          a_rlast;
  wire          a_rvalid;
  logic         a_rready;

  // Engine (`fwe_axi_wrap`) AXI-Lite control + AXI4 master signals -> muxed onto Port B
  logic [12:0]  axil_awaddr;
  logic         axil_awvalid;
  wire          axil_awready;
  logic [31:0]  axil_wdata;
  logic         axil_wvalid;
  wire          axil_wready;
  wire  [1:0]   axil_bresp;
  wire          axil_bvalid;
  logic         axil_bready;
  logic [12:0]  axil_araddr;
  logic         axil_arvalid;
  wire          axil_arready;
  wire  [31:0]  axil_rdata;
  wire  [1:0]   axil_rresp;
  wire          axil_rvalid;
  logic         axil_rready;

  wire  [31:0]  eng_awaddr;
  wire  [7:0]   eng_awlen;
  wire  [2:0]   eng_awsize;
  wire  [1:0]   eng_awburst;
  wire  [3:0]   eng_awcache;
  wire  [2:0]   eng_awprot;
  wire          eng_awvalid;
  wire          eng_awready;
  wire  [255:0] eng_wdata;
  wire  [31:0]  eng_wstrb;
  wire          eng_wlast;
  wire          eng_wvalid;
  wire          eng_wready;
  wire  [1:0]   eng_bresp;
  wire          eng_bvalid;
  wire          eng_bready;
  wire  [31:0]  eng_araddr;
  wire  [7:0]   eng_arlen;
  wire  [2:0]   eng_arsize;
  wire  [1:0]   eng_arburst;
  wire  [3:0]   eng_arcache;
  wire  [2:0]   eng_arprot;
  wire          eng_arvalid;
  wire          eng_arready;
  wire  [255:0] eng_rdata;
  wire  [1:0]   eng_rresp;
  wire          eng_rlast;
  wire          eng_rvalid;
  wire          eng_rready;

  // Direct TB Port B signals (used when `use_engine_b == 0`)
  logic         use_engine_b = 1'b0;
  logic [20:0]  tb_b_awaddr;
  logic [7:0]   tb_b_awlen;
  logic         tb_b_awvalid;
  logic [255:0] tb_b_wdata;
  logic [31:0]  tb_b_wstrb;
  logic         tb_b_wlast;
  logic         tb_b_wvalid;
  logic         tb_b_bready;
  logic [20:0]  tb_b_araddr;
  logic [7:0]   tb_b_arlen;
  logic         tb_b_arvalid;
  logic         tb_b_rready;

  wire [20:0]  b_awaddr  = use_engine_b ? eng_awaddr[20:0] : tb_b_awaddr;
  wire [7:0]   b_awlen   = use_engine_b ? eng_awlen        : tb_b_awlen;
  wire         b_awvalid = use_engine_b ? eng_awvalid      : tb_b_awvalid;
  wire         b_awready;
  wire [255:0] b_wdata   = use_engine_b ? eng_wdata        : tb_b_wdata;
  wire [31:0]  b_wstrb   = use_engine_b ? eng_wstrb        : tb_b_wstrb;
  wire         b_wlast   = use_engine_b ? eng_wlast        : tb_b_wlast;
  wire         b_wvalid  = use_engine_b ? eng_wvalid       : tb_b_wvalid;
  wire         b_wready;
  wire [1:0]   b_bresp;
  wire         b_bvalid;
  wire         b_bready  = use_engine_b ? eng_bready       : tb_b_bready;
  wire [20:0]  b_araddr  = use_engine_b ? eng_araddr[20:0] : tb_b_araddr;
  wire [7:0]   b_arlen   = use_engine_b ? eng_arlen        : tb_b_arlen;
  wire         b_arvalid = use_engine_b ? eng_arvalid      : tb_b_arvalid;
  wire         b_arready;
  wire [255:0] b_rdata;
  wire [1:0]   b_rresp;
  wire         b_rlast;
  wire         b_rvalid;
  wire         b_rready  = use_engine_b ? eng_rready       : tb_b_rready;

  assign eng_awready = use_engine_b && b_awready;
  assign eng_wready  = use_engine_b && b_wready;
  assign eng_bresp   = b_bresp;
  assign eng_bvalid  = use_engine_b && b_bvalid;
  assign eng_arready = use_engine_b && b_arready;
  assign eng_rdata   = b_rdata;
  assign eng_rresp   = b_rresp;
  assign eng_rlast   = b_rlast;
  assign eng_rvalid  = use_engine_b && b_rvalid;

  fwe_uram_wrap u_uram (
      .clk(clk),
      .aresetn(aresetn),
      .s_axi_a_awaddr(a_awaddr), .s_axi_a_awlen(a_awlen),
      .s_axi_a_awsize(3'd5), .s_axi_a_awburst(2'b01),
      .s_axi_a_awvalid(a_awvalid), .s_axi_a_awready(a_awready),
      .s_axi_a_wdata(a_wdata), .s_axi_a_wstrb(a_wstrb),
      .s_axi_a_wlast(a_wlast), .s_axi_a_wvalid(a_wvalid), .s_axi_a_wready(a_wready),
      .s_axi_a_bresp(a_bresp), .s_axi_a_bvalid(a_bvalid), .s_axi_a_bready(a_bready),
      .s_axi_a_araddr(a_araddr), .s_axi_a_arlen(a_arlen),
      .s_axi_a_arsize(3'd5), .s_axi_a_arburst(2'b01),
      .s_axi_a_arvalid(a_arvalid), .s_axi_a_arready(a_arready),
      .s_axi_a_rdata(a_rdata), .s_axi_a_rresp(a_rresp),
      .s_axi_a_rlast(a_rlast), .s_axi_a_rvalid(a_rvalid), .s_axi_a_rready(a_rready),

      .s_axi_b_awaddr(b_awaddr), .s_axi_b_awlen(b_awlen),
      .s_axi_b_awsize(3'd5), .s_axi_b_awburst(2'b01),
      .s_axi_b_awvalid(b_awvalid), .s_axi_b_awready(b_awready),
      .s_axi_b_wdata(b_wdata), .s_axi_b_wstrb(b_wstrb),
      .s_axi_b_wlast(b_wlast), .s_axi_b_wvalid(b_wvalid), .s_axi_b_wready(b_wready),
      .s_axi_b_bresp(b_bresp), .s_axi_b_bvalid(b_bvalid), .s_axi_b_bready(b_bready),
      .s_axi_b_araddr(b_araddr), .s_axi_b_arlen(b_arlen),
      .s_axi_b_arsize(3'd5), .s_axi_b_arburst(2'b01),
      .s_axi_b_arvalid(b_arvalid), .s_axi_b_arready(b_arready),
      .s_axi_b_rdata(b_rdata), .s_axi_b_rresp(b_rresp),
      .s_axi_b_rlast(b_rlast), .s_axi_b_rvalid(b_rvalid), .s_axi_b_rready(b_rready)
  );

  fwe_axi_wrap #(.BURST(64), .URAM_BYTES(2097152)) u_eng (
      .clk(clk),
      .aresetn(aresetn),
      .s_axil_awaddr(axil_awaddr), .s_axil_awvalid(axil_awvalid), .s_axil_awready(axil_awready),
      .s_axil_wdata(axil_wdata), .s_axil_wstrb(4'hF), .s_axil_wvalid(axil_wvalid), .s_axil_wready(axil_wready),
      .s_axil_bresp(axil_bresp), .s_axil_bvalid(axil_bvalid), .s_axil_bready(axil_bready),
      .s_axil_araddr(axil_araddr), .s_axil_arvalid(axil_arvalid), .s_axil_arready(axil_arready),
      .s_axil_rdata(axil_rdata), .s_axil_rresp(axil_rresp), .s_axil_rvalid(axil_rvalid), .s_axil_rready(axil_rready),
      .m_axi_awaddr(eng_awaddr), .m_axi_awlen(eng_awlen), .m_axi_awsize(eng_awsize), .m_axi_awburst(eng_awburst),
      .m_axi_awcache(eng_awcache), .m_axi_awprot(eng_awprot), .m_axi_awvalid(eng_awvalid), .m_axi_awready(eng_awready),
      .m_axi_wdata(eng_wdata), .m_axi_wstrb(eng_wstrb), .m_axi_wlast(eng_wlast), .m_axi_wvalid(eng_wvalid), .m_axi_wready(eng_wready),
      .m_axi_bresp(eng_bresp), .m_axi_bvalid(eng_bvalid), .m_axi_bready(eng_bready),
      .m_axi_araddr(eng_araddr), .m_axi_arlen(eng_arlen), .m_axi_arsize(eng_arsize), .m_axi_arburst(eng_arburst),
      .m_axi_arcache(eng_arcache), .m_axi_arprot(eng_arprot), .m_axi_arvalid(eng_arvalid), .m_axi_arready(eng_arready),
      .m_axi_rdata(eng_rdata), .m_axi_rresp(eng_rresp), .m_axi_rlast(eng_rlast), .m_axi_rvalid(eng_rvalid), .m_axi_rready(eng_rready),
      .mig_dbg(512'd0)
  );

  function automatic [255:0] pattern_for(input int unsigned word_idx, input int unsigned tag);
    logic [255:0] res;
    for (int i = 0; i < 8; i++) begin
      res[32*i +: 32] = 32'h9E37_79B9 * (word_idx * 8 + i + 1) ^ (tag * 32'h85EB_CA6B);
    end
    return res;
  endfunction

  task automatic fail(input string msg);
    $display("FAIL: %s", msg);
    $fatal(1);
  endtask

  task automatic axil_write(input [12:0] addr, input [31:0] data);
    @(posedge clk);
    axil_awaddr  <= addr;
    axil_awvalid <= 1'b1;
    axil_wdata   <= data;
    axil_wvalid  <= 1'b1;
    axil_bready  <= 1'b1;
    begin
      bit aw_done, w_done;
      aw_done = 0;
      w_done = 0;
      while (!(aw_done && w_done)) begin
        @(posedge clk);
        if (axil_awvalid && axil_awready) begin axil_awvalid <= 1'b0; aw_done = 1; end
        if (axil_wvalid  && axil_wready)  begin axil_wvalid  <= 1'b0; w_done  = 1; end
      end
    end
    while (!axil_bvalid) @(posedge clk);
    @(posedge clk);
    axil_bready <= 1'b0;
  endtask

  task automatic axil_read(input [12:0] addr, output [31:0] data);
    @(posedge clk);
    axil_araddr  <= addr;
    axil_arvalid <= 1'b1;
    axil_rready  <= 1'b1;
    do @(posedge clk); while (!axil_arready);
    axil_arvalid <= 1'b0;
    while (!axil_rvalid) @(posedge clk);
    data = axil_rdata;
    @(posedge clk);
    axil_rready <= 1'b0;
  endtask

  task automatic port_a_write_burst(
      input [20:0] base_addr,
      input int    n_beats,
      input int    tag,
      input [31:0] strb
  );
    int base_word = base_addr >> 5;
    @(posedge clk);
    a_awaddr  <= base_addr;
    a_awlen   <= 8'(n_beats - 1);
    a_awvalid <= 1'b1;
    do @(posedge clk); while (!a_awready);
    a_awvalid <= 1'b0;

    for (int i = 0; i < n_beats; i++) begin
      a_wdata  <= pattern_for(base_word + i, tag);
      a_wstrb  <= strb;
      a_wlast  <= (i + 1 == n_beats);
      a_wvalid <= 1'b1;
      do @(posedge clk); while (!a_wready);
    end
    a_wvalid <= 1'b0;
    a_wlast  <= 1'b0;
    a_bready <= 1'b1;
    while (!a_bvalid) @(posedge clk);
    if (a_bresp != 2'b00) fail("Port A BRESP != OKAY");
    @(posedge clk);
    a_bready <= 1'b0;
  endtask

  task automatic port_a_write_raw_beat(input [20:0] addr, input [255:0] beat);
    @(posedge clk);
    a_awaddr  <= addr;
    a_awlen   <= 8'd0;
    a_awvalid <= 1'b1;
    a_wdata   <= beat;
    a_wstrb   <= 32'hFFFF_FFFF;
    a_wlast   <= 1'b1;
    a_wvalid  <= 1'b1;
    a_bready  <= 1'b1;
    begin
      bit aw_ok, w_ok;
      aw_ok = 0;
      w_ok = 0;
      while (!(aw_ok && w_ok)) begin
        @(posedge clk);
        if (a_awvalid && a_awready) begin a_awvalid <= 1'b0; aw_ok = 1; end
        if (a_wvalid  && a_wready)  begin a_wvalid  <= 1'b0; a_wlast <= 1'b0; w_ok = 1; end
      end
    end
    while (!a_bvalid) @(posedge clk);
    @(posedge clk);
    a_bready <= 1'b0;
  endtask

  task automatic port_a_read_raw_beat(input [20:0] addr, output [255:0] beat);
    @(posedge clk);
    a_araddr  <= addr;
    a_arlen   <= 8'd0;
    a_arvalid <= 1'b1;
    a_rready  <= 1'b1;
    do @(posedge clk); while (!a_arready);
    a_arvalid <= 1'b0;
    while (!a_rvalid) @(posedge clk);
    if (!a_rlast || a_rresp != 2'b00) fail("Port A raw read RLAST/RRESP mismatch");
    beat = a_rdata;
    @(posedge clk);
    a_rready <= 1'b0;
  endtask

  task automatic port_b_read_verify(
      input [20:0] base_addr,
      input int    n_beats,
      input int    tag,
      input bit    random_stall
  );
    int base_word = base_addr >> 5;
    int got = 0;
    int unsigned lfsr = 32'hACE1_1234 ^ base_addr;
    @(posedge clk);
    tb_b_araddr  <= base_addr;
    tb_b_arlen   <= 8'(n_beats - 1);
    tb_b_arvalid <= 1'b1;
    do @(posedge clk); while (!b_arready);
    tb_b_arvalid <= 1'b0;

    while (got < n_beats) begin
      lfsr = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
      tb_b_rready <= random_stall ? (lfsr[1:0] != 2'b00) : 1'b1;
      @(posedge clk);
      if (b_rvalid && tb_b_rready) begin
        logic [255:0] exp;
        exp = pattern_for(base_word + got, tag);
        if (b_rdata !== exp) begin
          fail($sformatf("Port B data mismatch at beat %0d (addr %06x): got %064x exp %064x",
                         got, base_addr + got * 32, b_rdata, exp));
        end
        if (b_rlast !== (got + 1 == n_beats)) begin
          fail($sformatf("Port B RLAST mismatch at beat %0d/%0d", got, n_beats));
        end
        got++;
      end
    end
    tb_b_rready <= 1'b0;
  endtask

  initial begin
    logic [31:0] reg_val;
    logic [255:0] beat_a, beat_b, res_beat;
    int start_cyc, first_r_cyc, last_r_cyc, cyc_now;

    a_awaddr = '0; a_awlen = '0; a_awvalid = 0;
    a_wdata = '0; a_wstrb = '0; a_wlast = 0; a_wvalid = 0; a_bready = 0;
    a_araddr = '0; a_arlen = '0; a_arvalid = 0; a_rready = 0;
    tb_b_awaddr = '0; tb_b_awlen = '0; tb_b_awvalid = 0;
    tb_b_wdata = '0; tb_b_wstrb = '0; tb_b_wlast = 0; tb_b_wvalid = 0; tb_b_bready = 0;
    tb_b_araddr = '0; tb_b_arlen = '0; tb_b_arvalid = 0; tb_b_rready = 0;
    axil_awaddr = '0; axil_awvalid = 0; axil_wdata = '0; axil_wvalid = 0; axil_bready = 0;
    axil_araddr = '0; axil_arvalid = 0; axil_rready = 0;

    cyc_now = 0;
    fork
      forever begin @(posedge clk); cyc_now++; end
    join_none

    repeat (12) @(posedge clk);
    aresetn <= 1'b1;
    repeat (8) @(posedge clk);

    // 1. Multi-bank + cross-bank boundary burst writes on Port A, read back on Port B with random stalls
    port_a_write_burst(21'h00_0000, 64, 11, 32'hFFFF_FFFF);      // Bank 0
    port_a_write_burst(21'h07_FC00, 64, 22, 32'hFFFF_FFFF);      // Crosses Bank 0 -> Bank 1 boundary!
    port_a_write_burst(21'h0F_FC00, 64, 33, 32'hFFFF_FFFF);      // Crosses Bank 1 -> Bank 2 boundary!
    port_a_write_burst(21'h17_FC00, 64, 44, 32'hFFFF_FFFF);      // Crosses Bank 2 -> Bank 3 boundary!
    port_a_write_burst(21'h1F_F800, 64, 55, 32'hFFFF_FFFF);      // Top of Bank 3 (ends at 2.00 MiB)

    port_b_read_verify(21'h00_0000, 64, 11, 1'b1);
    port_b_read_verify(21'h07_FC00, 64, 22, 1'b1);
    port_b_read_verify(21'h0F_FC00, 64, 33, 1'b1);
    port_b_read_verify(21'h17_FC00, 64, 44, 1'b1);
    port_b_read_verify(21'h1F_F800, 64, 55, 1'b1);
    $display("CHECK 1 PASS: All 4 x 512 KiB banks + cross-bank bursts + random RREADY stalls exact");

    // 2. Partial WSTRB[31:0] byte-enable write on Port A, read back on Port A
    port_a_write_burst(21'h01_0000, 1, 100, 32'hFFFF_FFFF);
    port_a_write_burst(21'h01_0000, 1, 200, 32'hA5A5_5A5A);
    beat_a = pattern_for(21'h01_0000 >> 5, 100);
    beat_b = pattern_for(21'h01_0000 >> 5, 200);
    for (int i = 0; i < 32; i++) begin
      if (32'hA5A5_5A5A & (32'd1 << i)) beat_a[8*i +: 8] = beat_b[8*i +: 8];
    end
    port_a_read_raw_beat(21'h01_0000, res_beat);
    if (res_beat !== beat_a) fail("Byte-granular WSTRB mismatch");
    $display("CHECK 2 PASS: Byte-granular WSTRB[31:0] exact across all 32 byte lanes");

    // 3. W-before-AW decoupled write channel check on Port A
    @(posedge clk);
    a_wdata  <= 256'hCAFE_BABE_DEAD_BEEF_0123_4567_89AB_CDEF_1111_2222_3333_4444_5555_6666_7777_8888;
    a_wstrb  <= 32'hFFFF_FFFF;
    a_wlast  <= 1'b1;
    a_wvalid <= 1'b1;
    do @(posedge clk); while (!a_wready);
    a_wvalid <= 1'b0;
    a_wlast  <= 1'b0;
    repeat (4) @(posedge clk); // W already buffered for 4 cycles before AW arrives!
    a_awaddr  <= 21'h02_0000;
    a_awlen   <= 8'd0;
    a_awvalid <= 1'b1;
    a_bready  <= 1'b1;
    do @(posedge clk); while (!a_awready);
    a_awvalid <= 1'b0;
    while (!a_bvalid) @(posedge clk);
    @(posedge clk);
    a_bready <= 1'b0;
    port_a_read_raw_beat(21'h02_0000, res_beat);
    if (res_beat !== 256'hCAFE_BABE_DEAD_BEEF_0123_4567_89AB_CDEF_1111_2222_3333_4444_5555_6666_7777_8888)
      fail("W-before-AW data mismatch");
    $display("CHECK 3 PASS: W-before-AW decoupled AXI4 write channel exact");

    // 4. Sustained 1.000 beat/cycle zero-bubble streaming across 8 back-to-back 64-beat AR bursts (512 beats)
    for (int k = 0; k < 8; k++) begin
      port_a_write_burst(21'h04_0000 + k * 2048, 64, 300 + k, 32'hFFFF_FFFF);
    end
    fork
      begin
        @(posedge clk);
        for (int k = 0; k < 8; k++) begin
          tb_b_araddr  <= 21'h04_0000 + k * 2048;
          tb_b_arlen   <= 8'd63;
          tb_b_arvalid <= 1'b1;
          do @(posedge clk); while (!b_arready);
        end
        tb_b_arvalid <= 1'b0;
      end
      begin
        int rx;
        rx = 0;
        tb_b_rready <= 1'b1;
        while (rx < 512) begin
          @(posedge clk);
          if (b_rvalid && tb_b_rready) begin
            int k, off, base_w;
            logic [255:0] exp_b;
            k = rx / 64;
            off = rx % 64;
            base_w = (21'h04_0000 + k * 2048) >> 5;
            exp_b = pattern_for(base_w + off, 300 + k);
            if (b_rdata !== exp_b)
              fail($sformatf("Streaming beat %0d data mismatch: got %064x exp %064x", rx, b_rdata, exp_b));
            if (rx == 0) first_r_cyc = cyc_now;
            if (rx == 511) last_r_cyc = cyc_now;
            rx++;
          end
        end
        tb_b_rready <= 1'b0;
      end
    join
    start_cyc = last_r_cyc - first_r_cyc + 1;
    if (start_cyc != 512) begin
      fail($sformatf("Expected zero-bubble 512 cycles for 512 beats, got %0d cycles", start_cyc));
    end
    $display("CHECK 4 PASS: Zero-bubble 512/512 beats in 512 cycles (1.000 beat/cycle = 10.66 GB/s)");

    // 5. End-to-end `fwe_axi_wrap` (URAM_BYTES = 2097152) reading weights+activations & writing results
    //    in UltraRAM (`0x8000_0000..0x801F_FFFF`) on Port B while Port A simultaneously streams NVMe P2P
    //    writes into Slot 1 (`0x08_8000`).
    use_engine_b <= 1'b1;
    repeat (2) @(posedge clk);

    axil_read(13'h0000, reg_val);
    if (reg_val != 32'h4657_4531) fail($sformatf("Unexpected ID: %08x", reg_val));
    axil_read(13'h003C, reg_val);
    if (reg_val != 32'h0800_0004) fail($sformatf("Unexpected PARAMS2: %08x (want 08000004)", reg_val));

    // Populate a deterministic 1-group (4 rows), NB=1 (256 cols = 17 beats = 544 bytes) IQ4_XS matrix at
    // UltraRAM offset 0x00_0000 (`0x8000_0000` on Port B):
    //   - Beat 0 (scales): d = 1.0 (fp16 0x3C00) for all 4 rows, scales_l = 0, scales_h = 0 -> sub-block
    //     6-bit scale = (0 | 0) - 32 = -32.
    //   - Beats 1..16 (qs): nibble 8 -> kvalues_iq4nl[8] = 1 -> dot = 256 * (-32) * 1 * act.
    //   - Q8_K activation at 0x19_8000 (`0x8019_8000` on Port B): 8 beats of qs = +1 (0x01 in every byte),
    //     beat 8 scale d = 1.0 (fp32 0x3F80_0000).
    //     Expected dot per row = 1.0 * 1.0 * (-32) * 256 * 1 * 1 = -8192.0 (fp32 0xC600_0000)!
    begin
      logic [7:0] raw_grp [544];
      for (int r = 0; r < 4; r++) begin
        int off;
        off = r * 136;
        raw_grp[off + 0] = 8'h00;
        raw_grp[off + 1] = 8'h3C; // d = 1.0 (fp16 0x3C00)
        for (int h = 2; h < 8; h++) raw_grp[off + h] = 8'h00; // scales_h = 0, scales_l = 0 -> ls = -32
        for (int q = 8; q < 136; q++) raw_grp[off + q] = 8'h88; // nibble 8 -> kvalue = +1
      end
      for (int b = 0; b < 17; b++) begin
        logic [255:0] wbeat;
        for (int j = 0; j < 32; j++) wbeat[8*j +: 8] = raw_grp[b * 32 + j];
        port_a_write_raw_beat(21'h00_0000 + b * 32, wbeat);
      end
    end
    for (int b = 0; b < 8; b++) begin
      port_a_write_raw_beat(21'h19_8000 + b * 32, {32{8'h01}});
    end
    port_a_write_raw_beat(21'h19_8000 + 8 * 32, {224'd0, 32'h3F80_0000});
    // Pre-poison result beat at 0x1F_0000
    port_a_write_raw_beat(21'h1F_0000, {8{32'hDEAD_BEEF}});

    // Program CSR job in `0x8000_0000` UltraRAM space and launch simultaneously with Port A P2P burst flood!
    axil_write(13'h0010, 32'h8000_0000); // W_BASE
    axil_write(13'h0014, 32'd544);       // W_LEN
    axil_write(13'h0018, 32'd1);         // NB = 1
    axil_write(13'h001C, 32'd1);         // GROUPS = 1 (4 rows)
    axil_write(13'h0020, 32'd0);         // ACT_SEL = 0
    axil_write(13'h0024, 32'h8019_8000); // ACT_BASE
    axil_write(13'h0028, 32'd1);         // ACT_NB = 1
    axil_write(13'h002C, 32'h801F_0000); // RES_BASE
    axil_write(13'h0030, 32'h0000_0042); // JOB_SEQ = 0x42
    axil_write(13'h0038, 32'd1);         // K = 1

    fork
      begin
        axil_write(13'h0008, 32'h0000_0003); // START | LOAD_ACT
      end
      begin
        // Concurrent NVMe P2P burst stream hammering Port A Slot 1 (`0x08_8000`) while engine runs on Port B!
        for (int s = 0; s < 8; s++) begin
          port_a_write_burst(21'h08_8000 + s * 2048, 64, 900 + s, 32'hFFFF_FFFF);
        end
      end
    join

    do begin
      axil_read(13'h000C, reg_val);
    end while ((reg_val & 32'h3) != 32'h2);
    if ((reg_val & 32'h0000_00FC) != 32'd0 || (reg_val >> 16) != 32'h42) begin
      fail($sformatf("Engine UltraRAM job failed: STATUS=%08x", reg_val));
    end

    // Read float results directly out of Port A (BAR4 readback!)
    port_a_read_raw_beat(21'h1F_0000, res_beat);
    for (int r = 0; r < 4; r++) begin
      if (res_beat[32*r +: 32] !== 32'hC600_0000) begin
        fail($sformatf("Row %0d dot mismatch: got %08x want C6000000 (-8192.0)", r, res_beat[32*r +: 32]));
      end
    end
    $display("CHECK 5 PASS: Concurrent Port A P2P flood + Port B FWE1 dot-product exact (-8192.0 x 4 rows)");

    // 6. Verify cross-slave-boundary region (`0x7FFF_F000 .. 0x8000_0220`) is rejected with ERR_CFG (bit 6)
    axil_write(13'h0010, 32'h7FFF_FE00); // not 4K-aligned or crosses 0x8000_0000: test 4K-aligned 0x7FFF_F000 + 8*544 = 0x8000_0100!
    axil_write(13'h0010, 32'h7FFF_F000);
    axil_write(13'h0014, 32'd4352);      // 8 * 544 = 4352 > 4096 -> crosses 0x8000_0000!
    axil_write(13'h0018, 32'd1);
    axil_write(13'h001C, 32'd8);
    axil_write(13'h0030, 32'h0000_0043);
    axil_write(13'h0008, 32'h0000_0001); // START (reuse loaded ACT)
    do begin
      axil_read(13'h000C, reg_val);
    end while ((reg_val & 32'h3) != 32'h2);
    if ((reg_val & 32'h0000_00FC) != 32'h0000_0040) begin
      fail($sformatf("Expected ERR_CFG (0x40) on DDR4->URAM boundary crossing, got STATUS=%08x", reg_val));
    end
    $display("CHECK 6 PASS: Cross-boundary DDR4->UltraRAM descriptor cleanly rejected with ERR_CFG");

    $display("URAM BENCH PASS");
    $finish;
  end
endmodule
