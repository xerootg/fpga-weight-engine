# Milestone 1 RTL architecture: IQ4_XS x Q8_K dot-product pipeline

Status: RTL written and passing simulation (section 10). This is step 3 of `docs/m1-design.md`. It defines the streaming pipeline that turns
256-bit DDR4 read beats of IQ4_XS weight rows into fp32 row results, and the exact arithmetic it must reproduce.

## 1. What the pipeline must compute

### 1.1 Data formats (from ggml, `ggml/src/ggml-common.h`)

`block_iq4_xs`, 136 bytes per super-block of 256 weights (QK_K = 256), little-endian, in this byte order:

| Offset | Size | Field | Meaning |
|---|---|---|---|
| 0 | 2 | `d` | fp16 super-block scale |
| 2 | 2 | `scales_h` | high 2 bits of the eight 6-bit sub-block scales, 2 bits per sub-block, sub-block 0 in bits 1:0 |
| 4 | 4 | `scales_l` | low 4 bits of the scales; byte i holds sub-block 2i in bits 3:0 and 2i+1 in bits 7:4 |
| 8 | 128 | `qs` | 4-bit indices; sub-block ib uses `qs[16*ib .. 16*ib+15]`: low nibbles are elements 0..15, high nibbles are elements 16..31 |

Weight value = `kvalues_iq4nl[index]`, a fixed int8 table:
`-127, -104, -83, -65, -49, -35, -22, -10, 1, 13, 25, 38, 53, 69, 89, 113`.
Sub-block scale `ls_ib = ((scales_l >> 4*(ib&1)) & 0xf) | (((scales_h >> 2*ib) & 3) << 4)`, used as `ls_ib - 32`
(signed, -32..31).

`block_q8_K` (activations): fp32 `d`, 256 x int8 `qs`, 16 x int16 `bsums`. IQ4_XS has no block minimum, so
`bsums` is not used. `quantize_row_q8_K` clamps to `MIN(127, v)` with `|v| <= 127`, so activation values are in
-127..127 (never -128).

The FPGA never quantizes activations. The host sends the exact Q8_K bytes the CPU produced for the same matmul, so
both sides start from identical integers.

### 1.2 Which reference order (assumption, stated explicitly)

`docs/iq4xs-q8k-reference.md` is the byte-level reference; this section states the same choice of order.

ggml has two different summation orders for `ggml_vec_dot_iq4_xs_q8_K`, and they do not give bit-identical results:

- **Generic C** (`ggml-cpu/quants.c`, `ggml_vec_dot_iq4_xs_q8_K_generic`): per sub-block,
  `d1 = d4d8 * (ls - 32)` rounded to fp32, then `sumf += d1 * sumi` in one scalar fp32 chain of 8 adds per
  super-block. With GCC's default `-ffp-contract=fast` and FMA enabled, that line may or may not be fused, so even
  this path depends on compiler flags.
- **x86 AVX2** (`ggml-cpu/arch/x86/quants.c`, `__AVX2__` branch): integer work for the whole super-block in eight
  32-bit lanes, then one explicit fp32 FMA per lane per super-block, then a fixed horizontal sum. All rounding steps
  are explicit intrinsics, so the result does not depend on compiler flags.

**Milestone 1 matches the x86 AVX2 path bit for bit.** Reasons: the FPGA's host is x86 with AVX2 (no AVX-512
branch exists for this function, so any AVX2-capable x86 build takes it); the AVX2 order has no compiler-dependent
rounding; and its structure (exact integer super-block work, few float operations) is the cheaper one in fabric.
Exceptions to record: ARM/NEON hosts, the generic C build, and the AMX path (`ggml-cpu/amx`, Sapphire Rapids and
later, which has its own IQ4_XS kernel) each have a different order and will match only to within float rounding.
The function body was checked identical between the build box's llama.cpp fork and the upstream checkout used for
this document.

### 1.3 The AVX2 order, written out

For one row and one super-block `j`:

1. Products. `p_e = w_e * a_e` for the 256 elements, with `w_e` from the table, `a_e` the int8 activation.
2. Lanes. AVX2 lane `k` (k = 0..7) of a sub-block collects elements `4k .. 4k+3` of that sub-block
   (`maddubs` pairs adjacent bytes, `madd_epi16` pairs adjacent int16 and multiplies by `ls - 32`). Sub-blocks
   0,2,4,6 go to `sumi1` and 1,3,5,7 to `sumi2`, then they are added. Integer addition is exact and associative, so
   the result is simply:
   `L[j][k] = sum over ib = 0..7 of (ls_ib - 32) * sum over e = 4k..4k+3 of p_{32*ib + e}`
   Bound: `|L| <= 8 * 32 * 4 * 127 * 127 = 16,516,096 < 2^24`, so it fits in int25, and the conversion
   `_mm256_cvtepi32_ps` is exact. `maddubs` never saturates (`2 * 127 * 127 = 32,258 < 32,767`).
3. Scale. `D[j] = fp32(x.d) * y.d`, one fp32 multiply rounded to nearest even (fp16 to fp32 is exact).
4. Accumulate. `acc[k] = fma(D[j], float(L[j][k]), acc[k])`, a fused multiply-add with one rounding, for each lane
   `k`, super-blocks in increasing `j`, starting from `acc[k] = +0.0`.
5. Horizontal sum (`hsum_float_8`), three levels of fp32 adds:
   `result = ((acc0 + acc4) + (acc2 + acc6)) + ((acc1 + acc5) + (acc3 + acc7))`.

Everything before step 3 is exact integer arithmetic; any adder tree shape is allowed there. Steps 3 to 5 are the
only rounding points and their order is fixed. All float operations are IEEE binary32, round to nearest even,
subnormals kept (ggml does not set FTZ/DAZ), and signed zeros must follow IEEE rules, because the result is compared
as raw bits.

Checked while writing this document: a portable C model of steps 1 to 5 (`fmaf` for step 4) matched the AVX2
function bit for bit on 20,000 random rows of 1 to 64 super-blocks, including tiny `d` values that give
subnormal scales.

## 2. Throughput target and the shape that meets it

- MIG AXI read port: 256 bits at 333 MHz, one 32-byte beat per cycle at full rate (10.7 GB/s peak).
- 136 bytes per 256 weights is 4.25 beats per super-block, about 60.2 weights per cycle.
- The pipeline is built to accept **one 32-byte qs chunk (64 weights, two sub-blocks) per cycle**, so a
  super-block takes 4 compute cycles against 4.25 arrival cycles. Compute runs at 94% of the input rate at full DDR
  speed and never throttles the read stream. Real DDR efficiency (refresh, bank turns) only lowers the duty cycle.

### 2.1 Beat-to-block realignment (136 does not divide 32)

`lcm(136, 32) = 544` bytes = 17 beats = 4 super-blocks. Inside one 17-beat group, the block starts fall at byte
offsets 0, 136, 272, 408, which are 0, 8, 16, 24 modulo 32. The only misalignment is a multiple of 8 bytes, so the
realigner is a 4-way mux on 64-bit lanes, not a byte shifter.

Each block is presented as four output words: word 0 carries the 8-byte header **and** qs bytes 0..31 (40 bytes),
words 1..3 carry qs bytes 32..63, 64..95, 96..127 (32 bytes each). The realigner keeps a 2-beat window
`{beat[n+1], beat[n]}` (64 bytes) and a pointer `p` in {0, 8, 16, 24} into `beat[n]`:

| Output | Bytes taken | Window needed | Pointer after |
|---|---|---|---|
| header + chunk 0 | 40 at `p` | 2 beats always (p + 40 > 32) | p + 8, one beat consumed (two if p + 40 = 64) |
| chunk 1, 2, 3 | 32 at `p` | 1 beat if p = 0, else 2 beats | unchanged, one beat consumed |

Walking a group: block 0 at p = 0 (hdr+chunk0 ends at byte 40, p becomes 8), block 1 at 8, block 2 at 16, block 3
at 24 (hdr+chunk0 ends exactly at 64, both beats consumed, p becomes 0), so the group consumes exactly 17 beats.
The "1 beat if p = 0" rule matters at the very end of a stream, where no next beat will arrive.

Output rate is one word per cycle; input is consumed at up to 1.25 beats per cycle on header words. The window is a
2-entry skid register, so the realigner keeps `s_axis_tready` high whenever its output is accepted, and one bubble
per 17 output cycles is the natural slack.

**Stream constraint (host repack):** the total number of blocks in one job is a multiple of 4, so the job is a whole
number of beats. Row-group padding (section 2.3) already makes the block count a multiple of 4.

### 2.2 Activation buffer

- Q8_K activations of up to 16,384 elements (64 super-blocks): 16 KiB of int8 plus 64 fp32 scales.
- Read port: 512 bits (the 64 activations matching one qs chunk) per cycle. Address = `4*j + c` for super-block
  `j`, chunk `c`, so chunk `c` of super-block `j` reads activations `256*j + 64*c .. +63`, which are exactly
  sub-blocks `2c` and `2c+1`.
- Built as 8 x RAMB36 in 512 x 64 mode in parallel (512 bits wide, 512 deep): 512 entries are two 256-entry
  buffers, so the buffer is **ping-pong** for free: the host loads the next vector while the current one is used.
- Scales: 2 x 64 x 32 bits in distributed RAM (or one RAMB18).
- Host write format (repacked by the host library, not raw `block_q8_K`): a qs region of `K` bytes, then a scale
  region of `K/256` fp32 words. `bsums` are dropped.

### 2.3 Row interleaving to break the float recurrence

Step 4 of the reference is a recurrence: `acc[k]` of a row depends on the previous super-block of the same row. A
correctly rounded fp32 FMA at 333 MHz needs roughly 8 to 12 pipeline stages, but a row's next super-block arrives
only 4 cycles later. Instead of a faster FMA, the weight stream interleaves **R = 4 rows at super-block
granularity**:

```
row group g (rows 4g .. 4g+3), nb super-blocks per row:
  for j in 0 .. nb-1:
    for r in 0 .. 3:
      block(row 4g + r, super-block j)
```

This is a pure offline repack (`m1-design.md` already repacks rows into FPGA streams); the byte stream stays
sequential, so DDR efficiency is unchanged. Each `(row, lane)` accumulator is then revisited every `4 * R = 16`
cycles at the earliest, which is the latency budget for the FMA loop. Each activation chunk is read R times in a row
from the buffer, which costs nothing. Matrices whose row count is not a multiple of 4 are padded with zero blocks
(`d = 0`), whose results the host discards. R is a synthesis parameter; R = 4 is the minimum for a 16-cycle budget.

## 3. Module list and interfaces

All modules use one clock (`clk`, the MIG `ui_clk`, 333 MHz) and synchronous active-high `rst`. Streams are
valid/ready: a transfer happens on a cycle where both are high; data is held stable while valid is high and ready is
low. The weight input is AXI4-Stream (`tdata`, `tvalid`, `tready`, `tlast`).

```
 AXI4-Stream 256b     iq4xs_realign   iq4xs_decode       dot64          lane_accum
 (from DDR reader) -> (hdr+chunk)  -> (64 x int8 w,  -> (16 quad   -> (8 x int25 L
                                       2 x ls, d32)      sums)          per block)
                         act_buf (512b + d) ----------------^              |
                                                                           v
                                    result_fifo <- row_reduce <- lane_fma (8 x R acc)
                                    (AXIS 32b)    (hsum tree)    scale_mul (D per block)
```

| Module | Function | Ports (besides clk/rst) |
|---|---|---|
| `fwe_dot_top` | Wires the pipeline; holds job registers | `s_axis_w_*` (256b), activation write port, `m_axis_res_*` (32b), `cfg_nb[7:0]` (super-blocks per row, 1..128), `cfg_groups[15:0]` (row groups), `cfg_act_sel`, `start`, `busy`, `done`, `err_special` |
| `iq4xs_realign` | Beat-to-block gearbox, section 2.1 | in: `s_tdata[255:0]`, `s_tvalid`, `s_tready`, `s_tlast`; out: `hdr[63:0]`, `chunk[255:0]`, `cidx[1:0]`, `blk_last`, `valid`, `ready`, `err_align` (tlast not on a group boundary) |
| `iq4xs_decode` | Nibble to int8 through the table (64 x 4-input LUT functions), scale bits to two signed `ls - 32`, fp16 `d` to fp32 bits. Element order for chunk `c`: byte `i` (0..15) low nibble is element `i` and high nibble element `16+i` of sub-block `2c`; bytes 16..31 do the same for sub-block `2c+1` | in: `hdr`, `chunk`, `cidx`, `valid`, `ready`; out: `w[64][7:0]`, `ls0[5:0]`, `ls1[5:0]` (signed), `d32[31:0]` (on `cidx == 0`), tags |
| `act_buf` | Ping-pong activation buffer, section 2.2 | write: `wr_en`, `wr_buf`, `wr_addr[7:0]`, `wr_data[511:0]` (qs), `wd_en`, `wd_addr[5:0]`, `wd_data[31:0]` (scales); read: `rd_buf`, `rd_addr[7:0]` → `rd_qs[511:0]`, `rd_d[31:0]`, 2-cycle latency |
| `dot64` | 64 int8 x int8 products into 16 quad sums (elements 4k..4k+3 of each of the two sub-blocks) | in: `w[64]`, `a[64]`, `valid`; out: `quad[16][16:0]`, `valid`; fixed latency, no backpressure (stalls handled by a valid-gated pipeline and the upstream skid) |
| `lane_accum` | Per block: `L[k] += ls0 * quad[k] + ls1 * quad[8+k]` over the 4 chunks; emits 8 lanes when `cidx == 3` | in: `quad[16]`, `ls0`, `ls1`, `cidx`, `row_slot[1:0]`; out: `L[8][24:0]`, `row_slot`, `blk_valid` |
| `scale_mul` | `D = d32 * act_d`, one per block, as `fp32_fma(d32, act_d, -0.0)` (adding -0 leaves every product, including -0, unchanged, so this is an exact fp32 multiply) | in: `d32`, `act_d`, `valid`; out: `D[31:0]`, `valid` |
| `fp32_fma` | IEEE binary32 `RN(a*b + c)`, single rounding, subnormal in and out, signed zeros, NaN/Inf propagate and raise `special` | `a`, `b`, `c`, `in_valid` → `y`, `special`, `out_valid`; fully pipelined, latency `LAT_FMA` (13 register stages, see 10.1) |
| `lane_fma` | Holds `acc[R][8]` (32 x fp32 in LUTRAM); serializes the 8 lanes of each block onto 2 `fp32_fma` instances (lanes 2i, 2i+1 in cycle i), int25 to fp32 conversion on the way in; asserts the 16-cycle revisit rule | in: `L[8]`, `D`, `row_slot`, `first_sb`, `last_sb`; out: `acc[8]` of a finished row, `row_valid` |
| `row_reduce` | `((a0+a4)+(a2+a6)) + ((a1+a5)+(a3+a7))` with one `fp32_fma` in add mode (`b = 1.0`, exact same rounding as an add), 7 issues per row | in: `acc[8]`, `row_valid`; out: `res[31:0]`, `res_valid` |
| `result_fifo` | 512 x 32 FIFO (one RAMB18), AXI4-Stream out, `tlast` on the job's last row; backpressure stops `iq4xs_realign` input before it overflows (credit = free entries minus rows in flight) | `m_tdata[31:0]`, `m_tvalid`, `m_tready`, `m_tlast` |

Notes:

- The int25 lane value goes straight into the FMA as an integer multiplicand: the FMA's mantissa multiplier sees
  `24-bit D mantissa x 24-bit |L|` with an exact 48-bit product, so no separate int-to-float stage is needed (the
  conversion is exact anyway, section 1.3).
- One `fp32_fma` module serves multiply (`c = -0.0`), FMA, and add (`b = 1.0`). One verified float unit is cheaper
  to trust than three.
- `err_special` is sticky: any NaN or Inf seen (a corrupt fp16 `d`, or an overflow) tells the host to recompute
  those rows on the CPU. Overflow cannot happen for real models but is detected, not assumed away.

## 4. Product stage and DSP packing

`dot64` maps each group of 4 products onto a cascade of 4 DSP48E2 (`P = A*B + PCIN`, inputs staggered one cycle per
stage), giving the AVX2 lane quads directly: 16 chains x 4 = **64 DSPs**. `lane_accum` needs 16 multiplies of a
17-bit quad by a 6-bit scale per cycle: **16 DSPs** (or about 16 x 60 LUTs).

Packing two int8 MACs per DSP (the "shared operand" trick: `(w0 << 18 | w1) * a`, then split the product) needs two
products that share one operand. Within one row in one cycle every product has its own weight and its own
activation, so packing would need two rows' chunks in the same cycle (row interleave at chunk granularity plus a
chunk buffer) and sign-correction logic for the lower product bleeding into the upper. It would save about 32 DSPs
of 1,824 (under 2%). **Milestone 1 does not pack.** It becomes worth it only if compute width grows several times,
for example several DDR channels feeding one fabric, or wider-than-4-bit formats where products are the limit.

## 5. Resource estimate (XCKU5P: 1,824 DSP, 480 x 36 Kb BRAM, 64 URAM, about 217k LUT, 434k FF)

| Block | DSP | BRAM36 | LUT | FF |
|---|---|---|---|---|
| Weight input FIFO (512 x 256, absorbs DDR refresh gaps) | 0 | 8 | 200 | 600 |
| `iq4xs_realign` (320-bit 4:1 mux, 2-beat window) | 0 | 0 | 400 | 900 |
| `iq4xs_decode` (512 table outputs, scales, fp16 to fp32) | 0 | 0 | 650 | 700 |
| `act_buf` (ping-pong 2 x 16 KiB + scales) | 0 | 8 | 150 | 600 |
| `dot64` | 64 | 0 | 100 | 1,500 |
| `lane_accum` | 16 | 0 | 400 | 500 |
| 4 x `fp32_fma` (scale, 2 lanes, reduce) | 8 to 12 | 0 | 4,000 to 6,000 | 4,000 |
| `lane_fma` state, `row_reduce`, control | 0 | 0 | 800 | 1,000 |
| `result_fifo` | 0 | 0.5 | 50 | 100 |
| **Total** | **about 90 (5%)** | **about 17 (3.5%)** | **about 8k (4%)** | **about 10k (2.5%)** |

URAM is unused; it is the obvious home if the activation buffer ever grows past 16,384 elements. The XDMA + MIG
shell from step 1 is much larger than this pipeline, so the pipeline does not set the device size. Numbers are
estimates for planning, to be replaced by post-synthesis utilization.

## 6. Latency

| Stage | Cycles |
|---|---|
| Input FIFO + realign | 3 |
| Decode | 1 |
| Activation read (BRAM with output register), overlapped with decode | 2 |
| `dot64` (4-deep DSP cascade with input/output registers) | 7 |
| `lane_accum` (scale multiply, add) | 3 |
| int25 to fp32 conversion | 3 |
| `lane_fma` serialize + `fp32_fma` | 4 + 13 |
| `row_reduce` (3 dependent levels x 13, issues overlapped) | 41 |
| Result FIFO | 2 |
| **Last beat of a row group to its first result** | **about 80 cycles, 0.25 µs** |

Steady state is set by the input: a matvec of `M` rows x `K` columns takes about
`ceil(M/4) * 4 * (K/256) * 4.25 / eta` cycles, `eta` the DDR read efficiency. Example: 1,024 rows x 5,120 takes
87,040 beats, 261 µs at full rate. The 0.25 µs pipeline latency and fill are negligible against the per-call DMA
overhead in `m1-design.md`.

## 7. Bit-exactness argument, summarized

1. All integer steps (table lookup, products, quads, `ls` scaling, lane sums) are exact; their tree shape is free.
2. `D` is one RN fp32 multiply of the same two inputs as the CPU.
3. Each lane does the same FMA chain as the CPU (same operands, same order `j = 0, 1, 2, ...`, start `+0.0`). Row
   interleaving changes when the FMAs run, not their order within a row.
4. The final sum uses the exact AVX2 tree.
5. `fp32_fma` is verified against a correctly rounded reference (C `fmaf` from glibc, which is correctly rounded)
   on random inputs plus edge cases: subnormal inputs and results, exact cancellation, ties, signed zeros, values
   near overflow.

If all five hold, the FPGA result equals `ggml_vec_dot_iq4_xs_q8_K` (AVX2 build) bit for bit.

## 8. Simulation plan (Vivado XSIM 2026.1, BASIC licence)

- **Reference vectors from ggml itself.** A small C generator built against the llama.cpp tree on the build box,
  compiled with `-mavx2 -mfma -mf16c`: random float weight rows quantized with ggml's own `quantize_row_iq4_xs`,
  random activations with `quantize_row_q8_K`, expected results from `ggml_vec_dot_iq4_xs_q8_K`. It writes the
  repacked weight stream (as 256-bit beats, R = 4 interleave, padding), the activation qs and scales, and expected
  fp32 bits, as `$readmemh` hex files. It also cross-checks a portable C model of section 1.3 against the AVX2
  function, so the spec in this document is itself tested.
- **Unit benches:** `fp32_fma` against `fmaf` vectors (millions of cases are cheap in XSIM for one small module);
  `iq4xs_realign` against a byte-stream model with random `tvalid` gaps and output stalls.
- **Full bench:** K = 256, 5,120 and 16,384; row counts 1, 3, 4, 13 (padding paths); random input gaps and random
  `m_axis_res_tready`; one all-zero activation super-block (`y.d = 0`); one weight block with `d = 0`. Pass = every
  result bit-identical.
- **XSIM limits:** stay far below the 50K instance cap by writing per-element logic as vector `always_comb` /
  `always_ff` code, not one module instance per weight. Infer DSPs from `*` with `(* use_dsp = "yes" *)` rather
  than instantiating `DSP48E2` primitives, which also keeps simulation fast.
- **Language subset:** synthesizable SystemVerilog-2012 that both XSIM 2026.1 and Vivado synthesis accept: `logic`,
  packed arrays, `always_ff` / `always_comb`, parameters, functions, `generate`. No interfaces or classes in RTL;
  testbenches may use `$readmemh`, `$fopen` / `$fscanf` and immediate assertions.
- **Build-box discipline:** compile and simulate inside a memory-capped `systemd-run` scope (4 GiB is enough for
  XSIM), never alongside a second implementation build.

## 9. Open points

- Done: `docs/iq4xs-q8k-reference.md` holds the reference order; the portable C model lives in
  `host/refgen/refgen.cpp` and is checked against the AVX2 kernel on every vector run.
- Arm64 hosts (for example a GH200) run the NEON order and will match only to within float rounding. Milestone 1
  targets the x86 AVX2 host only.
- `fp32_fma` latency: it needs 13 stages at 333 MHz (section 10.1), which fits R = 4 (`LAT < 16`); if it ever needs
  more than 15, raise R to 5 or 6 (repack change only).
- Clock crossing for activation writes: the XDMA side runs on its own clock. Plan: dual-clock BRAM ports (write on
  the XDMA clock, read on `ui_clk`) and a synchronized ping-pong select. Simulation starts single-clock.
- The streaming DDR reader (step 2) supplies `s_axis_w`; AXI bursts must not cross 4 KiB, so 128-beat bursts.

## 10. Implementation and simulation results (step 3)

RTL is in `hw/rtl/`, benches and scripts in `hw/sim/`, the reference generator in `host/refgen/`.

### 10.1 Changes from the plan above

- **Custom `fp32_fma`, no Floating-Point Operator IP.** The pipeline does not depend on what the Vivado IP offers
  (fused or not, subnormal flushing). `fp32_fma.sv` is a single-rounding binary32 FMA with subnormals kept and
  IEEE signed zeros: the exact 48-bit product and the addend are aligned in a 77-bit field with a sticky bit, then
  normalized and rounded to nearest even. NaN results are the canonical quiet NaN and raise `special` (the host
  recomputes those rows); x86 would propagate a payload instead, which does not matter because such rows are
  flagged.
- **`row_reduce` uses three `fp32_fma` units, one per tree level, not one.** With `nb = 1` (K = 256) a row
  finishes every 4 cycles and needs 7 adds, which one unit cannot issue. One unit per level is busy at most 4
  cycles per row, so the reduction never stalls. Total: 6 `fp32_fma` (scale, 2 lane, 3 reduce).
- **`D` is formed when the block's last word (`cidx` 3) passes decode**, not with the header. Input gaps between
  the words of one block would otherwise let `D` and the lane sums drift apart in time. Both now have a fixed
  latency from that word (`t0 + 2 + LAT`); the lane sums go through a `LAT - 8` register delay. `LAT` must be in
  13..15 for R = 4 (`fp32_fma` needs 13 stages, `lane_fma` checks `LAT < 4R`).
- **`fp32_fma` is split by hand into 13 register stages** (no reliance on retiming): operands and specials (1),
  the 24x24 multiply in DSPs (2 to 4, with the addend aligned in parallel), product alignment as a coarse shift by
  multiples of 16 then a fine shift, each with its sticky bit (5, 6), add or both subtractions with a select on the
  borrow (7), leading-one search per 8-bit group then across groups (8, 9), exponent and normalization shift
  amount (10), normalization shift coarse and fine with the round decision (11, 12), round increment and pack
  (13). A first version with three functional stages synthesized to about 160 MHz.
- **Job start is pipelined**: `start` latches the configuration and the word and beat counts are computed over
  three cycles (`busy` is high from the cycle after `start`; the input opens when the counts are loaded).
  `cfg_nb` of 0 or above 128 raises `err_align` and the job does not run.
- **`lane_accum` has three stages** (scale products, their sum, accumulator), matching the budget in section 6;
  the accumulator add is the only loop.
- **`iq4xs_realign` accepts a beat while at most 8 lanes are held**, so `s_axis_w_tready` depends on registers
  only. With the output ready every cycle the buffer never holds more than 8 lanes, so this does not throttle the
  input. The buffer's next state is computed for both outcomes of the output handshake and selected last.
- **Lane values are converted int25 to fp32 before the FMA** (exact, three register stages: magnitude,
  leading-one position, shift and pack) rather than feeding the
  integer into the FMA's multiplier; this keeps one plain binary32 FMA for every use.
- `result_fifo` reads asynchronously (LUTRAM, about 33 x 8 LUTs per 64 entries); a RAMB18 version with a
  registered read is a later timing change. `act_buf` is single-clock, as planned for simulation.
- `iq4xs_realign` is a 12-lane (3-beat) buffer of 64-bit lanes instead of a 2-beat window: simpler to get right,
  same throughput (it accepts a beat whenever at most 8 lanes remain after this cycle's output).

### 10.2 Reference vectors

`host/refgen/refgen.cpp` links the fork's `libggml-cpu` and `libggml-base` (x86 build box, `GGML_NATIVE=ON`:
AVX2, FMA, F16C). Weights are quantized with `ggml_quantize_chunk(GGML_TYPE_IQ4_XS, ...)` or are raw edge-case
blocks; activations with `quantize_row_q8_K`. Expected values come from `ggml_vec_dot_iq4_xs_q8_K` (the
dispatched AVX2 kernel) and `ggml_vec_dot_iq4_xs_q8_K_generic`; both symbols are exported from `libggml-cpu.so`, so
the harness calls them directly. It also checks the portable C model of `iq4xs-q8k-reference.md` section 7 against
the AVX2 kernel (0 mismatches in every run so far).

| Job | K | Rows (padded) | Content |
|---|---|---|---|
| `k256` | 256 | 18 (20) | ggml-quantized gaussian weights, gaussian activations; 2 padding rows |
| `k4096` | 4,096 | 16 (16) | same |
| `k5120` | 5,120 | 17 (20) | same, 20 super-blocks per row |
| `edge` | 512 | 14 (16) | activations all -127 then an all-zero super-block (`d8 = 0`); rows at the lane bound (scale -32 and +31, kvalue -127 and 113), `d = +0`, `d = -0`, smallest subnormal and largest finite fp16 `d`, random raw blocks |
| `tiny` | 512 | 12 (12) | activations near 1e-36 and small fp16 `d`, so `D` and partial sums are subnormal |
| `k16384` | 16,384 | 7 (8) | same, 64 super-blocks per row |
| `k17408` | 17,408 | 9 (12) | same, 68 super-blocks per row (`ffn_down` of the 27B target) |
| `k32768` | 32,768 | 4 (4) | same, 128 super-blocks per row (the `cfg_nb` maximum) |
| `rand` | 1,024 | 61 (64) | random raw blocks: every scale and nibble pattern, both signs of `d` |

`host/refgen/fmagen.c` writes `fp32_fma` vectors checked against glibc `fmaf` (correctly rounded): all 5,832
combinations of 18 special values (zeros, subnormals, min normal, one, max, Inf, NaN), plus random cases: full
random bits, near-exact cancellation, subnormal-heavy, products underflowing, the pipeline's own `D * L + acc`
shape, overflow, and large exponent gaps.

### 10.3 Results (XSIM 2026.1, batch, 4 GiB memory cap)

- `fp32_fma`: 205,832 vectors (seed 12345) and 1,005,832 vectors (seed 777): **0 mismatches**.
- Full pipeline, 7 jobs per vector set, 156 rows of which 145 are real and 11 are all-zero padding rows (`d = 0`,
  expected 0; they test the row interleave, not the arithmetic). Two vector sets (seeds 12345 and 777), input idle
  0 to 80% of cycles, result `tready` low 10 to 95% of cycles, and runs with an 8-entry result FIFO to exercise
  the credit backpressure: **every row bit-identical to `ggml_vec_dot_iq4_xs_q8_K` (AVX2)**, `tlast` on the last
  row, no error flags, and no result after a job's last row (the bench holds `tready` high for 400 cycles after
  each job and fails on any extra result; a mutant that pushes one extra row is caught).
- Against the generic C kernel the same outputs differ in 88 of 156 rows (seed 12345); the largest relative
  difference is 5.0e-6 (a few ulps). This is the expected order difference of `iq4xs-q8k-reference.md` section 6,
  not an error: the generic kernel rounds 25 times per super-block in one serial chain, the AVX2 kernel 9 times in
  8 lanes. Matching the generic order bit for bit would need a dependent chain of 8 rounded float adds per
  super-block into one scalar (about 80 cycles of adder latency against 4 cycles of input, so R of about 20
  instead of 4), and would then disagree with the x86 host instead. The bench reports the difference to the generic kernel but does not gate on it.
- With `tvalid` always high and `tready` always high, the input accepts exactly 1 beat per cycle between its first
  and last beat for nb = 64 / 16 groups, nb = 20 / 48 groups, nb = 1 / 512 groups and nb = 8 / 8 groups; including
  job start and drain that is 0.93 to 0.995 beats per cycle. With the bench's own start and drain on the short
  vector jobs, 6,375 beats took 6,935 cycles (91%).
- `fp32_fma` also passes with `LAT = 15` (two extra output registers).

### 10.4 Timing (out-of-context synthesis, xcku5p-2, 3.000 ns clock, no retiming)

Post-synthesis worst slack, before placement and routing:

| Block | WNS |
|---|---|
| `fp32_fma` (LAT 13) | +0.93 ns |
| `lane_fma` (with its two `fp32_fma`) | +0.93 ns |
| `row_reduce` (with its three `fp32_fma`) | +0.93 ns |
| `lane_accum` | +1.57 ns |
| `iq4xs_realign` | +1.38 ns |
| `fwe_dot_top` with `act_buf`, `dot64`, `iq4xs_decode`, `fp32_fma`, `lane_fma`, `row_reduce` and `result_fifo` as black boxes (control, job start, credit, realign, `lane_accum`, int25 conversion) | +1.29 ns |

The whole top did not fit a 4 GiB synthesis memory cap, hence the split. Not yet covered: `dot64`, `iq4xs_decode`,
`act_buf`, `result_fifo` (asynchronous LUTRAM read) and the paths between blocks; routed timing.

### 10.5 Not yet verified

- Routed timing, and a whole-top synthesis.
- Resource use against section 5. `lane_fma`'s `acc[R][8]` is currently inferred as registers (two writes per
  cycle), not LUTRAM.
- Clock crossing for activation writes (section 9).

### 10.6 Reproducing

On an x86 Linux box with the llama.cpp fork built (`build/bin/libggml-cpu.so`) and Vivado 2026.1:

```
source <Vivado install>/settings64.sh
hw/sim/run_all.sh <llama.cpp dir> hw/sim/vectors 12345
# or step by step:
host/refgen/build.sh <llama.cpp dir> hw/sim/work/refgen
hw/sim/work/refgen/refgen hw/sim/vectors 12345
hw/sim/work/refgen/fmagen 200000 12345 > hw/sim/vectors/fma.hex
hw/sim/run_sim.sh hw/sim/vectors all SEED=1 GAP=30 STALL=30
# timing check of one block (out of context, 3.0 ns):
vivado -mode batch -nojournal -source hw/syn/ooc_synth.tcl -tclargs fp32_fma build/ooc_fma hw/rtl/fp32_fma.sv
# result-FIFO credit backpressure: FDEPTH at its minimum, R*K_MAX = 16
FDEPTH=16 hw/sim/run_sim.sh hw/sim/vectors dot SEED=6 GAP=20 STALL=90
```

`run_sim.sh` prints `FMA PASS` / `PASS` or `FAIL` with the first mismatching rows; `+TRACE=<n>` prints internal
block and row events.
