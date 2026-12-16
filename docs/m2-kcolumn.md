# Milestone 2 step 2.1: K-column engine mode

Design for the K-column engine mode sketched in `fwe-notes/docs/dayrun/2026-12-11.md` Task 3. Written 2026-12-15
before the RTL. M1 is on the board (`docs/m1-hw-integration.md`): one activation vector per weight stream,
bit-exact, 7.66 GB/s. This step feeds K activation vectors from the same weight stream so the engine joins the
multi-column (MTP / n-gram) passes that carry most production decode. The first consumer is the fwe-engine
`backend-fpga` (which today only offloads K = 1 passes, `--fpga-max-k 1`); the llama.cpp hook follows the same
protocol.

## Goal

One job computes `groups * 4` rows for K activation columns (K = 1..K_MAX, runtime register). K independent
copies of the M1 float pipeline keep, per column, the integer arithmetic and float summation order of the
single-column AVX2 `ggml_vec_dot_iq4_xs_q8_K`, so every (row, column) result is bit-identical to the CPU's
per-column result.

## Decisions

1. **K_MAX = 4 build-time, K runtime 1..4.** The per-column cost from the M1 utilization split is about 8.8 k
   LUTs + 16 RAMB36 per column without DSP packing (dot64 0.8 k, lane_accum 0.5 k, five fp32_fma ~7.5 k,
   act_buf 16 RAMB36); K = 4 lands near 45 k engine LUTs (~39% of the chip with the shell). DSP48E2 packing
   (two MACs per DSP, shared weight operand) is a later pass; it only pays from K = 4 and is pure area, not
   protocol.
2. **Row-major result stream, `fwe_axi_wr` unchanged.** All K columns share the weight path and therefore
   produce each row's K floats in the same cycle (identical pipeline latencies, same tags). The dot top pushes
   them row-major (row 0 columns 0..K-1, row 1 columns 0..K-1, ...) into the existing result FIFO at one fp32
   per cycle. A row group of R rows costs K*R FIFO entries instead of R, so the credit math scales by K. The
   writer still packs 8 fp32 per 256-bit beat; the result region is `groups * 4 * K * 4` bytes. A row arrives
   every >= 4 cycles and K <= 4 floats are pushed per row, so one push port is enough.
3. **K act_buf instances, not wider addresses.** Every column's dot64 reads the same (j, cidx) address each
   cycle, so each column needs its own read port: K instances, each written with its own column's blob and read
   at the shared address. The activation write port is demuxed by column in the copy state machine.
4. **Activation layout: K blobs back to back.** Column c's blob (same layout as M1: `256*nb` qs bytes then the
   padded fp32 scales) sits at `ACT_BASE + c * blob_bytes`, `blob_bytes = act_beats * 32`. `LOAD_ACT` copies all
   K blobs. The resident-half check tracks the K of the last load per half: a job without `LOAD_ACT` may only
   use `j_k <= h_k[half]` (columns beyond the last load would read stale data).
5. **New register `K` at 0x00E** (RW, 1..K_MAX; 0 or above K_MAX fails the configuration check like `NB`).
   `PARAMS` exposes K_MAX in bits [15:8] (was reserved 0). `W_LEN`, `NB`, `GROUPS` are per-column and unchanged.
6. **Bit-exactness scope.** K = 1 must reproduce M1 bit for bit (the K = 1 build is the regression gate). For
   K = 2..4 every (row, column) is exact against the per-column AVX2 `vec_dot` order. ggml's tiled kernel for
   ne11 >= 8 has a different float order; K_MAX = 4 stays inside the `vec_dot` regime.
7. **Shared decode fanout.** `iq4xs_decode` outputs (`dec_w` 512 bits, `dec_ls0/ls1`, `dec_cidx`, `dec_d32`) fan
   out to K pipelines. At K = 4 the 512-bit `dec_w` fanout is 4 loads per bit; no replication needed. The scale
   FMA inputs `act_d` differ per column, so each column keeps its own `D = d * d8` FMA (M1 shares one; here
   `dec_d32` is shared, `act_d[c]` is not).
8. **Tag widths unchanged.** The tag pipeline (TW, TW2) is shared: all columns run the same (slot, j, cidx)
   sequence, so one tag serves K pipelines and the K result packer.

## Register and layout changes (BAR0 + 0x6000 segment)

| Offset | Name | Change |
|---|---|---|
| 0x00E | `K` | new RW, columns per job, 1..K_MAX (out of range reads back 0 and fails the check) |
| 0x00F | `PARAMS2` | new RO, [7:0] K_MAX (PARAMS keeps its M1 layout) |
| 0x024 | `ACT_BASE` | column c blob at `ACT_BASE + c * act_beats * 32`; host slots widened to 256 KiB each (0x7FF0_0000 and 0x7FF4_0000, adjacent below the result slots; a K = 4, NB = 128 region is 133,120 bytes) |
| 0x02C | `RES_BASE` | result region is `groups * 4 * K * 4` bytes (rows * K floats) |

Checks added to `CHK3`: `1 <= j_k <= K_MAX`; without `LOAD_ACT`, `j_k <= h_k[j_sel]`; activation region end
covers K blobs; result region end uses the K-scaled size (overlap rules unchanged).

## Work order

| Step | What | Where |
|---|---|---|
| KC1 | `fwe_dot_top`: K pipelines (act_buf x K, scale FMA x K, dot64 x K, lane_accum x K, conv x K, lane_fma x K, row_reduce x K), row-major packer, credit scaling | RTL | done |
| KC2 | `fwe_axi_top`: `K` register, K-blob activation copy (column demux), resident `h_k` tracking, K-scaled checks, `PARAMS2` | RTL | done |
| KC3 | `tb_fwe_axi` + refgen: K = 1 regression (M1 bit-exact), K = 2 and K = 4 jobs against per-column AVX2 | sim | done |
| KC4 | `run_all.sh` green on the box (XSIM, 4 GiB cap): all 5 benches PASS, k256x4/k4096x2/k5120x4 bad=0 in every AXI profile | box | done 2026-12-15 |
| KC5 | Board build + `fwe-test` K modes (H1K/H2K/H4K) | box, board | done 2026-12-15 |
| KC6 | fwe-engine `backend-fpga` K-column jobs, `--fpga-max-k` above 1, live A/B | fwe-engine | - |

## Measurements

### Build (2026-12-15)

Vivado 2026.1, `hw/shell/build_fwe.tcl`, 1 job: timing met at 333 MHz on the first try, WNS +0.056 ns,
WHS +0.010 ns (tighter than the M1 build's +0.191: four more pipelines share the ui_clk). MIG calibrated
at DDR4-2666, DQS gate tracking running.

### Hardware tests (2026-12-15, xdma `poll_mode=1`)

| test | result |
|---|---|
| H0 | ID/PARAMS/PARAMS2 read back (R=4, LAT=13, log2 FDEPTH=9, NB_MAX=128, K_MAX=4), PASS |
| H1 refgen jobs | 24 jobs (12 shapes, load + resident), 584 rows, 0 mismatches, PASS |
| H2 random stress, seed 777 | 1,000 jobs with random K 1..4, NB, groups, bases and resident reuse, 80,912 rows, 303.7 MB of weights, 0 mismatches, PASS |
| H4 1 GiB stream | 7.66 GB/s, 0.719 beats/cycle, 0 mismatches, PASS (same as M1: the weight path is unchanged) |

K-column per-call timings (H4, 100 calls each, `ffn_up` 2,264 rows x K = 5,120, resident activation):

| shape | engine median | call median | host overhead |
|---|---|---|---|
| ffn_up K=1 | 805.5 us | 843.7 us | 38.1 us |
| ffn_up K=2 | 807.1 us | 862.4 us | 55.2 us |
| ffn_up K=4 | 810.4 us | 865.6 us | 55.2 us |

One weight stream serves K columns at the same 7.6 GB/s, so the engine's effective weight rate scales
with K: K=4 delivers about 30.5 GB/s of weight bytes per token against 7.6 GB/s at K=1. The extra
engine time for K=4 is ~5 us (~0.6%) — the per-column pipelines add no stall on the board, matching the
simulation. The host overhead grows slightly with K (the activation region is K times larger, one H2C).

Results go back into this document as they are measured.
