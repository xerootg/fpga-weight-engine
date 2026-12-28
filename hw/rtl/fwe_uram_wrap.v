// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_uram_wrap: Verilog-2001 module-reference top wrapping `fwe_uram_sram` (2.00 MiB = 64 x URAM288,
// dual-port 256-bit AXI4-MM slave on the 333.25 MHz MIG `ui_clk` domain).
module fwe_uram_wrap (
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 clk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi_a:s_axi_b, ASSOCIATED_RESET aresetn" *)
    input  wire         clk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire         aresetn,

    // Port A (2.00 MiB, PCIe BAR4 / NVMe P2P side)
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a AWADDR" *)
    (* X_INTERFACE_PARAMETER = "PROTOCOL AXI4, DATA_WIDTH 256, ADDR_WIDTH 21, ID_WIDTH 0, MAX_BURST_LENGTH 256, NUM_READ_OUTSTANDING 32, NUM_WRITE_OUTSTANDING 32, SUPPORTS_NARROW_BURST 0, READ_WRITE_MODE READ_WRITE, HAS_LOCK 0, HAS_QOS 0, HAS_REGION 0, HAS_CACHE 0, HAS_PROT 0" *)
    input  wire [20:0]  s_axi_a_awaddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a AWLEN" *)
    input  wire [7:0]   s_axi_a_awlen,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a AWSIZE" *)
    input  wire [2:0]   s_axi_a_awsize,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a AWBURST" *)
    input  wire [1:0]   s_axi_a_awburst,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a AWVALID" *)
    input  wire         s_axi_a_awvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a AWREADY" *)
    output wire         s_axi_a_awready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a WDATA" *)
    input  wire [255:0] s_axi_a_wdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a WSTRB" *)
    input  wire [31:0]  s_axi_a_wstrb,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a WLAST" *)
    input  wire         s_axi_a_wlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a WVALID" *)
    input  wire         s_axi_a_wvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a WREADY" *)
    output wire         s_axi_a_wready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a BRESP" *)
    output wire [1:0]   s_axi_a_bresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a BVALID" *)
    output wire         s_axi_a_bvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a BREADY" *)
    input  wire         s_axi_a_bready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a ARADDR" *)
    input  wire [20:0]  s_axi_a_araddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a ARLEN" *)
    input  wire [7:0]   s_axi_a_arlen,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a ARSIZE" *)
    input  wire [2:0]   s_axi_a_arsize,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a ARBURST" *)
    input  wire [1:0]   s_axi_a_arburst,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a ARVALID" *)
    input  wire         s_axi_a_arvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a ARREADY" *)
    output wire         s_axi_a_arready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a RDATA" *)
    output wire [255:0] s_axi_a_rdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a RRESP" *)
    output wire [1:0]   s_axi_a_rresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a RLAST" *)
    output wire         s_axi_a_rlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a RVALID" *)
    output wire         s_axi_a_rvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_a RREADY" *)
    input  wire         s_axi_a_rready,

    // Port B (2.00 MiB, FWE1 engine + XDMA M_AXI side at 0x8000_0000..0x801F_FFFF)
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b AWADDR" *)
    (* X_INTERFACE_PARAMETER = "PROTOCOL AXI4, DATA_WIDTH 256, ADDR_WIDTH 21, ID_WIDTH 0, MAX_BURST_LENGTH 256, NUM_READ_OUTSTANDING 32, NUM_WRITE_OUTSTANDING 32, SUPPORTS_NARROW_BURST 0, READ_WRITE_MODE READ_WRITE, HAS_LOCK 0, HAS_QOS 0, HAS_REGION 0, HAS_CACHE 0, HAS_PROT 0" *)
    input  wire [20:0]  s_axi_b_awaddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b AWLEN" *)
    input  wire [7:0]   s_axi_b_awlen,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b AWSIZE" *)
    input  wire [2:0]   s_axi_b_awsize,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b AWBURST" *)
    input  wire [1:0]   s_axi_b_awburst,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b AWVALID" *)
    input  wire         s_axi_b_awvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b AWREADY" *)
    output wire         s_axi_b_awready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b WDATA" *)
    input  wire [255:0] s_axi_b_wdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b WSTRB" *)
    input  wire [31:0]  s_axi_b_wstrb,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b WLAST" *)
    input  wire         s_axi_b_wlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b WVALID" *)
    input  wire         s_axi_b_wvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b WREADY" *)
    output wire         s_axi_b_wready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b BRESP" *)
    output wire [1:0]   s_axi_b_bresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b BVALID" *)
    output wire         s_axi_b_bvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b BREADY" *)
    input  wire         s_axi_b_bready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b ARADDR" *)
    input  wire [20:0]  s_axi_b_araddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b ARLEN" *)
    input  wire [7:0]   s_axi_b_arlen,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b ARSIZE" *)
    input  wire [2:0]   s_axi_b_arsize,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b ARBURST" *)
    input  wire [1:0]   s_axi_b_arburst,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b ARVALID" *)
    input  wire         s_axi_b_arvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b ARREADY" *)
    output wire         s_axi_b_arready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b RDATA" *)
    output wire [255:0] s_axi_b_rdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b RRESP" *)
    output wire [1:0]   s_axi_b_rresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b RLAST" *)
    output wire         s_axi_b_rlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b RVALID" *)
    output wire         s_axi_b_rvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 s_axi_b RREADY" *)
    input  wire         s_axi_b_rready
);

  reg rst_q = 1'b1;
  (* max_fanout = 64 *) reg rst = 1'b1;
  always @(posedge clk) begin
    rst_q <= ~aresetn;
    rst   <= rst_q;
  end

  fwe_uram_sram u_uram (
      .clk(clk),
      .rst(rst),
      .s_axi_a_awaddr(s_axi_a_awaddr),
      .s_axi_a_awlen(s_axi_a_awlen),
      .s_axi_a_awsize(s_axi_a_awsize),
      .s_axi_a_awburst(s_axi_a_awburst),
      .s_axi_a_awvalid(s_axi_a_awvalid),
      .s_axi_a_awready(s_axi_a_awready),
      .s_axi_a_wdata(s_axi_a_wdata),
      .s_axi_a_wstrb(s_axi_a_wstrb),
      .s_axi_a_wlast(s_axi_a_wlast),
      .s_axi_a_wvalid(s_axi_a_wvalid),
      .s_axi_a_wready(s_axi_a_wready),
      .s_axi_a_bresp(s_axi_a_bresp),
      .s_axi_a_bvalid(s_axi_a_bvalid),
      .s_axi_a_bready(s_axi_a_bready),
      .s_axi_a_araddr(s_axi_a_araddr),
      .s_axi_a_arlen(s_axi_a_arlen),
      .s_axi_a_arsize(s_axi_a_arsize),
      .s_axi_a_arburst(s_axi_a_arburst),
      .s_axi_a_arvalid(s_axi_a_arvalid),
      .s_axi_a_arready(s_axi_a_arready),
      .s_axi_a_rdata(s_axi_a_rdata),
      .s_axi_a_rresp(s_axi_a_rresp),
      .s_axi_a_rlast(s_axi_a_rlast),
      .s_axi_a_rvalid(s_axi_a_rvalid),
      .s_axi_a_rready(s_axi_a_rready),
      .s_axi_b_awaddr(s_axi_b_awaddr),
      .s_axi_b_awlen(s_axi_b_awlen),
      .s_axi_b_awsize(s_axi_b_awsize),
      .s_axi_b_awburst(s_axi_b_awburst),
      .s_axi_b_awvalid(s_axi_b_awvalid),
      .s_axi_b_awready(s_axi_b_awready),
      .s_axi_b_wdata(s_axi_b_wdata),
      .s_axi_b_wstrb(s_axi_b_wstrb),
      .s_axi_b_wlast(s_axi_b_wlast),
      .s_axi_b_wvalid(s_axi_b_wvalid),
      .s_axi_b_wready(s_axi_b_wready),
      .s_axi_b_bresp(s_axi_b_bresp),
      .s_axi_b_bvalid(s_axi_b_bvalid),
      .s_axi_b_bready(s_axi_b_bready),
      .s_axi_b_araddr(s_axi_b_araddr),
      .s_axi_b_arlen(s_axi_b_arlen),
      .s_axi_b_arsize(s_axi_b_arsize),
      .s_axi_b_arburst(s_axi_b_arburst),
      .s_axi_b_arvalid(s_axi_b_arvalid),
      .s_axi_b_arready(s_axi_b_arready),
      .s_axi_b_rdata(s_axi_b_rdata),
      .s_axi_b_rresp(s_axi_b_rresp),
      .s_axi_b_rlast(s_axi_b_rlast),
      .s_axi_b_rvalid(s_axi_b_rvalid),
      .s_axi_b_rready(s_axi_b_rready)
  );

endmodule
