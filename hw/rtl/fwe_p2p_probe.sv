// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_p2p_probe: one-shot PCIe peer-read probe for the M5 NVMe study (docs/m5-nvme-weight-store-feasibility.md).
// The host writes a target PCIe address (the peer device's BAR) and a card-DDR4 destination into the
// CSR, then pulses trigger. The probe hands one H2C descriptor straight to the XDMA engine through
// the descriptor-bypass interface (h2c_dsc_byp), so the ENGINE - not the host - issues the memory-read
// TLPs at the target address. The returned bytes land in card DDR4 at dst_addr; the host reads them
// back through the xdma C2H channel and compares with its own read of the same peer offset.
// Read-only toward the peer by construction: an H2C descriptor generates memory-read requests only.
module fwe_p2p_probe (
    input  logic        aclk,        // xdma axi_aclk, 250 MHz - also the H2C engine clock
    input  logic        aresetn,

    // CSR slave, on the BAR0 AXI-Lite fabric (axi_smc_1)
    input  logic [11:0] s_axi_awaddr,
    input  logic        s_axi_awvalid,
    output logic        s_axi_awready,
    input  logic [31:0] s_axi_wdata,
    input  logic [3:0]  s_axi_wstrb,
    input  logic        s_axi_wvalid,
    output logic        s_axi_wready,
    output logic [1:0]  s_axi_bresp,
    output logic        s_axi_bvalid,
    input  logic        s_axi_bready,
    input  logic [11:0] s_axi_araddr,
    input  logic        s_axi_arvalid,
    output logic        s_axi_arready,
    output logic [31:0] s_axi_rdata,
    output logic [1:0]  s_axi_rresp,
    output logic        s_axi_rvalid,
    input  logic        s_axi_rready,

    // XDMA H2C channel 0 descriptor bypass (interface xdma_dsc_bypass, fabric = master)
    output logic        h2c_dsc_byp_load,
    output logic [63:0] h2c_dsc_byp_src_addr,
    output logic [63:0] h2c_dsc_byp_dst_addr,
    output logic [27:0] h2c_dsc_byp_len,
    output logic [15:0] h2c_dsc_byp_ctl,
    input  logic        h2c_dsc_byp_ready,

    output logic [31:0] status       // sticky observability: synthesis keeps the cell alive
);

  // ---- CSR ----
  // Address keys are the BYTE offsets the interface carries; the write executes one cycle
  // after the W beat so a same-cycle AW+W pair still uses the freshly latched address.
  localparam logic [11:0] A_SRC_LO  = 12'h000;
  localparam logic [11:0] A_SRC_HI  = 12'h004;
  localparam logic [11:0] A_DST_LO  = 12'h008;
  localparam logic [11:0] A_DST_HI  = 12'h00c;
  localparam logic [11:0] A_LEN     = 12'h010;
  localparam logic [11:0] A_CTRL    = 12'h014;  // bit0: trigger (host writes 1, clears by writing 0)
  localparam logic [11:0] A_STATUS  = 12'h018;  // bit0: busy, bit1: descriptor accepted, bit2: ready seen
  localparam logic [11:0] A_DBG     = 12'h01c;  // [15:0] load-pulse count, [31:16] wreq count

  logic [31:0] src_lo, src_hi, dst_lo, dst_hi, len, dbg;
  logic        trigger, busy, accepted, ready_seen, fired;

  logic awreq, wreq, arreq;
  logic [31:0] rdata_mux;

  // write strobe: both aw and w seen (single-beat CSR writes only)
  logic aw_full, w_full;
  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      aw_full <= 1'b0; w_full <= 1'b0;
    end else begin
      if (s_axi_awvalid && s_axi_awready) aw_full <= 1'b1;
      else if (s_axi_bvalid && s_axi_bready) aw_full <= 1'b0;
      if (s_axi_wvalid && s_axi_wready) w_full <= 1'b1;
      else if (s_axi_bvalid && s_axi_bready) w_full <= 1'b0;
    end
  end
  assign awreq = s_axi_awvalid && s_axi_awready;
  assign wreq  = s_axi_wvalid && s_axi_wready;
  assign arreq = s_axi_arvalid && s_axi_arready;
  assign s_axi_awready = !aw_full;
  assign s_axi_wready  = !w_full;

  logic [11:0] awaddr_q, araddr_q;
  logic [31:0] wdata_q;
  logic        wpend;
  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      src_lo <= 32'd0; src_hi <= 32'd0; dst_lo <= 32'd0; dst_hi <= 32'd0;
      len    <= 32'd0; dbg    <= 32'd0;
      trigger<= 1'b0;  busy   <= 1'b0; accepted <= 1'b0; ready_seen <= 1'b0;
      fired  <= 1'b0;  wpend <= 1'b0; wdata_q <= 32'd0;
      awaddr_q <= '0;  araddr_q <= '0;
    end else begin
      if (awreq) awaddr_q <= s_axi_awaddr;
      if (wreq) begin
        wdata_q <= s_axi_wdata;
        wpend   <= 1'b1;
        dbg[31:16] <= dbg[31:16] + 16'd1;
      end else if (wpend) begin
        wpend <= 1'b0;
        case (awaddr_q)
          A_SRC_LO: src_lo <= wdata_q;
          A_SRC_HI: src_hi <= wdata_q;
          A_DST_LO: dst_lo <= wdata_q;
          A_DST_HI: dst_hi <= wdata_q;
          A_LEN:    len    <= wdata_q;
          A_CTRL:   trigger<= wdata_q[0];
          default: ;
        endcase
      end
      if (arreq) araddr_q <= s_axi_araddr;

      // descriptor handoff: one shot per trigger (host must clear trigger to re-arm)
      if (!busy && !fired && trigger) begin
        busy  <= 1'b1;
        fired <= 1'b1;
      end
      if (busy && h2c_dsc_byp_ready) begin
        busy       <= 1'b0;
        accepted   <= 1'b1;
        dbg        <= dbg + 32'd1;
      end
      if (!trigger) begin
        accepted <= 1'b0;
        fired    <= 1'b0;
      end
      if (h2c_dsc_byp_ready) ready_seen <= 1'b1;
    end
  end

  assign h2c_dsc_byp_load     = busy;
  assign h2c_dsc_byp_src_addr = {src_hi, src_lo};
  assign h2c_dsc_byp_dst_addr = {dst_hi, dst_lo};
  assign h2c_dsc_byp_len      = len[27:0];
  assign h2c_dsc_byp_ctl      = 16'h0000;   // no stop/eop bits needed on the bypass bus

  assign status = {29'd0, ready_seen, accepted, busy};

  // read mux
  always_comb begin
    case (araddr_q)
      A_SRC_LO: rdata_mux = src_lo;
      A_SRC_HI: rdata_mux = src_hi;
      A_DST_LO: rdata_mux = dst_lo;
      A_DST_HI: rdata_mux = dst_hi;
      A_LEN:    rdata_mux = len;
      A_CTRL:   rdata_mux = {31'd0, trigger};
      A_STATUS: rdata_mux = status;
      A_DBG:    rdata_mux = dbg;
      default:  rdata_mux = 32'hdead_beef;
    endcase
  end

  logic r_full;
  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      r_full <= 1'b0;
    end else if (arreq) begin
      r_full <= 1'b1;
    end else if (s_axi_rvalid && s_axi_rready) begin
      r_full <= 1'b0;
    end
  end
  assign s_axi_arready = !r_full;
  assign s_axi_rvalid  = r_full;
  assign s_axi_rdata   = rdata_mux;
  assign s_axi_rresp   = 2'b00;
  assign s_axi_bresp   = 2'b00;
  assign s_axi_bvalid  = aw_full && w_full;
endmodule
