// hamming_select: streaming SimHash key selector (lab sketch, not part of milestone 1).
// Each input beat carries LANES 64-bit key signatures (a 256-bit DDR4 MIG beat = 4 keys).
// Pass 1 (mode=0): build a histogram of Hamming distance to the query signature (65 bins).
// Pass 2 (mode=1): emit the index of every key whose distance <= thr (host picks thr from the
// histogram so that about k keys pass). One beat per clock, fixed latency of 2 cycles.
// GPL-3.0-only.
module hamming_select #(
    parameter int LANES = 4,
    parameter int IDXW  = 24
) (
    input  logic                  clk,
    input  logic                  rst,
    input  logic                  mode,          // 0 = histogram, 1 = emit
    input  logic [63:0]           qsig,
    input  logic [6:0]            thr,
    input  logic                  in_valid,
    input  logic [LANES*64-1:0]   in_sig,
    input  logic [IDXW-1:0]       in_base,       // index of lane 0 of this beat
    output logic [LANES-1:0]      out_hit,
    output logic [IDXW-1:0]       out_base,
    output logic                  out_valid,
    output logic [31:0]           hist [65]
);
    logic [6:0] hd [LANES];
    logic [6:0] hd_q [LANES];
    logic       v_q;
    logic [IDXW-1:0] base_q;

    always_comb begin
        for (int l = 0; l < LANES; l++) hd[l] = $countones(in_sig[l*64 +: 64] ^ qsig);
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            v_q <= 1'b0; out_valid <= 1'b0;
            for (int b = 0; b < 65; b++) hist[b] <= '0;
        end else begin
            // stage 1: register distances
            v_q <= in_valid;
            base_q <= in_base;
            for (int l = 0; l < LANES; l++) hd_q[l] <= hd[l];
            // stage 2: histogram update or threshold compare
            out_valid <= v_q & mode;
            out_base  <= base_q;
            for (int l = 0; l < LANES; l++) out_hit[l] <= (hd_q[l] <= thr);
            if (v_q && !mode) begin
                for (int b = 0; b < 65; b++) begin
                    automatic int c = 0;
                    for (int l = 0; l < LANES; l++) c += (hd_q[l] == b);
                    hist[b] <= hist[b] + c;
                end
            end
        end
    end
endmodule
