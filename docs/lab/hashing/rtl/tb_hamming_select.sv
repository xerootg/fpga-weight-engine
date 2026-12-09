// Self-checking bench: random signatures, compare histogram and hit list with a behavioural model.
// GPL-3.0-only.
module tb_hamming_select;
    localparam int LANES = 4, NBEATS = 4096, N = LANES * NBEATS;
    logic clk = 0, rst = 1, mode = 0, in_valid = 0;
    logic [63:0] qsig;
    logic [6:0] thr;
    logic [LANES*64-1:0] in_sig;
    logic [23:0] in_base;
    logic [LANES-1:0] out_hit;
    logic [23:0] out_base;
    logic out_valid;
    logic [31:0] hist [65];
    logic [63:0] sig [N];
    int ref_hist [65];
    int nhit, ref_hit, errors, cyc;
    hamming_select #(.LANES(LANES)) dut (.*);
    always #1.5 clk = ~clk;
    always @(posedge clk) cyc <= cyc + 1;
    always @(posedge clk) if (out_valid) for (int l = 0; l < LANES; l++) begin
        automatic int i = out_base + l;
        automatic bit want = $countones(sig[i] ^ qsig) <= thr;
        if (out_hit[l] != want) errors++;
        nhit += out_hit[l];
    end
    initial begin
        errors = 0; nhit = 0; cyc = 0;
        qsig = {$urandom, $urandom};
        for (int i = 0; i < N; i++) begin
            // half the keys are near the query (few flipped bits), half random
            sig[i] = (i % 2) ? {$urandom, $urandom} : (qsig ^ (64'(1) << ($urandom % 64)) ^ (64'(1) << ($urandom % 64)));
        end
        for (int b = 0; b < 65; b++) ref_hist[b] = 0;
        for (int i = 0; i < N; i++) ref_hist[$countones(sig[i] ^ qsig)]++;
        repeat (4) @(posedge clk); rst = 0;
        for (int pass = 0; pass < 2; pass++) begin
            mode = pass;
            if (pass == 1) begin
                // pick the smallest threshold that passes at least N/16 keys
                automatic int acc = 0;
                thr = 0;
                for (int b = 0; b < 65; b++) begin acc += hist[b]; if (acc >= N / 16) begin thr = b; break; end end
                ref_hit = 0;
                for (int b = 0; b <= thr; b++) ref_hit += ref_hist[b];
            end
            for (int j = 0; j < NBEATS; j++) begin
                @(negedge clk);
                in_valid = 1; in_base = j * LANES;
                for (int l = 0; l < LANES; l++) in_sig[l*64 +: 64] = sig[j*LANES + l];
            end
            @(negedge clk) in_valid = 0;
            repeat (4) @(posedge clk);
            if (pass == 0) for (int b = 0; b < 65; b++) if (hist[b] != ref_hist[b]) begin
                errors++; $display("hist[%0d] %0d != %0d", b, hist[b], ref_hist[b]);
            end
        end
        if (nhit != ref_hit) begin errors++; $display("hits %0d != %0d", nhit, ref_hit); end
        $display("RESULT keys=%0d thr=%0d hits=%0d errors=%0d", N, thr, nhit, errors);
        $finish;
    end
endmodule
