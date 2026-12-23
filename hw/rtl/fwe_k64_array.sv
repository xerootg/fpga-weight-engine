// SPDX-License-Identifier: GPL-3.0-only
//
// fwe_k64_array: K=64 MAC array skeleton for the in-context go/no-go build (M2 study 4).
// Structure, not function: 64 columns x 16 DSP48E2 = 1,024 DSPs in the 666.5 MHz tail domain,
// each DSP one int8 MAC per cycle (DSP48E2 has no SIMD mode and independent dual-int8 packing
// pollutes the product, so the array runs at the doubled clock instead of packing); the 16 DSPs
// of a column cascade through PCIN so each column cycle sums 16 products, and the column
// accumulator adds one partial per cycle over the 320-cycle row. Activation store: 9 banks of
// 4,096 x 72 (URAM288-shaped), dual-port, serving the 32 active sub-tile columns through
// per-column 32-byte buffers on a two-cycle TDM. Operand values come from counters: this
// skeleton exists so synthesis and place-and-route measure its LUT/FF/DSP/BRAM/URAM and the
// tail-domain timing in context, not to compute anything.
module fwe_k64_array (
    input  logic        clk,       // 666.5 MHz tail domain
    input  logic        rstn,
    output logic [31:0] status
);
  localparam int COLS   = 64;
  localparam int DSPC   = 16;    // DSPs per column
  localparam int BANKS  = 9;
  localparam int AWD    = 12;    // act bank word address bits (4096)

  logic [9:0] cyc;               // row cycle counter, 320 cycles per row
  logic [5:0] row;
  always_ff @(posedge clk) begin
    if (!rstn) begin
      cyc <= '0;
      row <= '0;
    end else if (cyc == 10'd319) begin
      cyc <= '0;
      row <= row + 1'b1;
    end else begin
      cyc <= cyc + 1'b1;
    end
  end

  // ---- activation store: 9 banks x 4096 x 72 (URAM288-shaped, dual port) ----
  logic [71:0] act_rdata [BANKS];
  logic [71:0] act_wdata [BANKS];
  logic [AWD-1:0] act_waddr [BANKS];
  logic act_wen [BANKS];
  // one memory variable per bank (Vivado's 1M-bit limit per variable)

  // weight register file: 16 bytes shared by all columns, rolling stream
  logic [7:0] wr [DSPC];
  always_ff @(posedge clk) begin
    if (!rstn) begin
      for (int j = 0; j < DSPC; j++) wr[j] <= 8'(j * 7 + 1);
    end else begin
      for (int j = 0; j < DSPC; j++) wr[j] <= wr[j] + 8'(j + 3);
    end
  end

  // ---- per-column buffers, DSP chains, accumulators ----
  logic [127:0] colbuf [COLS][2];  // 2 x 16 B ping-pong per column
  logic [8:0] col_raddr [COLS];
  logic col_load [COLS];
  logic [8:0] bank_raddr [BANKS];
  logic [71:0] bank_rdata [BANKS];
  logic [8:0] rr [BANKS];

  // bank read addresses roll; banks serve their columns through the per-column buffers
  always_ff @(posedge clk) begin
    for (int b = 0; b < BANKS; b++) rr[b] <= rr[b] + 9'd64;
  end

  // skeleton write ports: rolling-counter writes so the store's write side is real logic
  always_comb begin
    for (int b = 0; b < BANKS; b++) begin
      act_wen[b]   = 1'b1;
      act_waddr[b] = 12'({3'b0, cyc[8:0]}) + 12'(b * 97);
      act_wdata[b] = {wr[8], wr[7], wr[6], wr[5], wr[4], wr[3], wr[2], wr[1], wr[0]};
    end
  end

  generate
    for (genvar c = 0; c < COLS; c++) begin : g_col
      localparam int BANK = (c * 5120) / 36864;
      // buffer load: column c loads on cycle parity (c[1]) from its bank's read port
      assign col_load[c] = (cyc[1] == c[1]) && rstn;
      always_ff @(posedge clk) begin
        if (!rstn) begin
          colbuf[c][0] <= '0;
          colbuf[c][1] <= '0;
        end else if (col_load[c]) begin
          colbuf[c][cyc[0]] <= bank_rdata[BANK];
        end
      end
      // the column's 16 DSPs consume 16 bytes of the active buffer half
      wire [127:0] acts = colbuf[c][~cyc[0]];

      // DSP chain: P_j = A_j*B_j + PCIN(j-1); A_j = acts[8*j +: 8], B_j = wr[j]
      logic [47:0] pc [DSPC];
      logic [47:0] p [DSPC];
      if (1) begin : g_dsp
        for (genvar j = 0; j < DSPC; j++) begin : g_d
          wire [29:0] a_port = {{22{acts[8*j+7]}}, acts[8*j +: 8]};
          wire [17:0] b_port = {{10{wr[j][7]}}, wr[j]};
          if (j == 0) begin : g_first
            (* DONT_TOUCH = "TRUE" *) DSP48E2 #(
              .AREG(1), .BREG(1), .MREG(1), .PREG(1), .DREG(0),
              .USE_MULT("MULTIPLY"), .USE_SIMD("ONE48")
            ) u_dsp (
              .A(a_port), .B(b_port), .C(48'd0), .PCIN(48'd0),
              .P(p[j]), .PCOUT(pc[j]), .CARRYIN(1'b0), .CARRYOUT(),
              .CLK(clk),
              .ALUMODE(4'b0000), .OPMODE(7'b0000101),  // P = M (DRC REQP-2107: X=Y=M for multiply)
              .D(24'd0), .CARRYINSEL(3'd0),
              .INMODE(5'b00000), .RSTC(1'b0), .RSTM(1'b0), .RSTP(1'b0),
              .RSTA(!rstn), .RSTB(!rstn), .RSTCTRL(!rstn), .RSTD(!rstn), .RSTINMODE(1'b0),
              .CEA1(1'b0), .CEA2(1'b1), .CEB1(1'b0), .CEB2(1'b1), .CED(1'b0),
              .CEC(1'b0), .CEM(1'b1), .CEP(1'b1), .CECARRYIN(1'b0), .CECTRL(1'b1),
              .RSTALLCARRYIN(1'b0), .MULTSIGNIN(1'b0), .MULTSIGNOUT()
            );
          end else begin : g_rest
            (* DONT_TOUCH = "TRUE" *) DSP48E2 #(
              .AREG(1), .BREG(1), .MREG(1), .PREG(1), .DREG(0),
              .USE_MULT("MULTIPLY"), .USE_SIMD("ONE48")
            ) u_dsp (
              .A(a_port), .B(b_port), .C(48'd0), .PCIN(pc[j-1]),
              .P(p[j]), .PCOUT(pc[j]), .CARRYIN(1'b0), .CARRYOUT(),
              .CLK(clk),
              .ALUMODE(4'b0000), .OPMODE(7'b0010101),  // P = M + PCIN (Z=PCIN, X=Y=M per REQP-2107)
              .D(24'd0), .CARRYINSEL(3'd0),
              .INMODE(5'b00000), .RSTC(1'b0), .RSTM(1'b0), .RSTP(1'b0),
              .RSTA(!rstn), .RSTB(!rstn), .RSTCTRL(!rstn), .RSTD(!rstn), .RSTINMODE(1'b0),
              .CEA1(1'b0), .CEA2(1'b1), .CEB1(1'b0), .CEB2(1'b1), .CED(1'b0),
              .CEC(1'b0), .CEM(1'b1), .CEP(1'b1), .CECARRYIN(1'b0), .CECTRL(1'b1),
              .RSTALLCARRYIN(1'b0), .MULTSIGNIN(1'b0), .MULTSIGNOUT()
            );
          end
        end
      end

      // column accumulator: one partial per cycle over the 320-cycle row
      (* DONT_TOUCH = "TRUE" *) logic [31:0] acc;
      always_ff @(posedge clk) begin
        if (!rstn || cyc == 10'd0) acc <= 32'd0;
        else                       acc <= acc + 32'(p[DSPC-1]);
      end
    end
  endgenerate

  // act banks: write from a rolling counter, read per the column TDM
  genvar gb;
  generate
    for (gb = 0; gb < BANKS; gb++) begin : g_actbank
      (* DONT_TOUCH = "TRUE" *) logic [71:0] mem [0:4095];   // 294,912 bits, under Vivado's per-variable limit
      always_ff @(posedge clk) begin
        if (act_wen[gb]) mem[act_waddr[gb]] <= act_wdata[gb];
      end
      assign bank_rdata[gb] = mem[rr[gb]];
    end
  endgenerate

  assign status = row[5:0] ^ cyc[8:0];
endmodule
