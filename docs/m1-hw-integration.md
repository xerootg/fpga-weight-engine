# Milestone 1 hardware integration: `fwe_dot_top` in the XDMA + DDR4 shell

Status: built and running on the board (section 11): timing met at 333 MHz, every hardware test bit-exact
against ggml, 7.66 GB/s on a 1 GiB weight stream. The AXI bench passes bit-exact and the block design validates
(section 10). This covers steps 2 and 4 of `docs/m1-design.md`: put the simulated pipeline
(`docs/m1-rtl-architecture.md`) into the proven XDMA + MIG block design, feed it from DDR4, and drive it from a
Linux host program that checks every result against ggml bit for bit.

## 0. Two facts that change the plan

1. **The AXI-Lite BAR has no free space today.** The base design's BAR0 is 32 KiB and is fully assigned:
   QSPI at 0x0000, SYSMON at 0x1000, GPIO 0 (USR_ACCESS) at 0x2000, DNA at 0x3000, and the DDR4 reset/status GPIO
   (`axi_gpio_1`) at **0x4000 with a 16 KiB range** (0x4000 to 0x7FFF). A new segment at 0x6000 would overlap
   it. The plan shrinks `axi_gpio_1` to 4 KiB (its registers stay at 0x4000, so the existing reset recipe and
   host tools do not change) and puts the engine at **0x6000, 8 KiB**. 0x5000 stays free.
2. **`ffn_down` does not fit the current activation buffer.** The target model (27B, d = 5120, n_ff = 17408)
   has `ffn_down` with K = 17408 = **68 super-blocks**; `act_buf` and `cfg_nb` stop at 64. Splitting K into two
   jobs and adding the partial rows would change the float order and lose bit-exactness. The plan raises the
   limit to **128 super-blocks** (K up to 32,768): `act_buf` grows to 2 x 512 entries (16 RAMB36 instead of 8),
   `cfg_nb` becomes 8 bits, `j_cnt` and the read addresses gain one bit. The float order per row is unchanged for
   any `nb`, so bit-exactness is not affected; a K = 17408 job joins the simulation set. This is work step W1
   (section 9).

Also: the board sits in a Gen3 **x4** slot on the build box (measured H2C about 3.4 GB/s, C2H about 2.2 GB/s), not
x8. That only matters for weight loading time, not for the per-call path.

## 1. Block diagram

```
                     XDMA (axi_aclk, 250 MHz)
          M_AXI (256b) |                    | M_AXI_LITE
                       v                    v
              axi_smc  S00              axi_smc_1  S00
                       S01 <---+            M00..M04  existing peripherals
                       |       |            M05 ------------+  (CDC inside SmartConnect)
                       M00     |                            |
                       v       |                            v
                 MIG DDR4      |   ui_clk 333 MHz   +--------------------------------------------+
                 (2 GB,        +---- m_axi (256b) --| fwe_axi_top                                |
                  ui_clk)                           |  fwe_regs (AXI-Lite slave, s_axil)          |
                                                    |  fwe_rd   AR issue, credit vs read FIFO     |
                                                    |  rd_fifo  512 x 256b                        |
                                                    |    +-> act_load -> act_buf write ports      |
                                                    |    +-> s_axis_w  -> fwe_dot_top             |
                                                    |  fwe_wr   m_axis_res -> 8 rows/beat -> AW/W |
                                                    |  counters                                   |
                                                    +--------------------------------------------+
```

One AXI4 master (`m_axi`, read and write channels, 256-bit data, 32-bit address, one ID) goes to a second slave
port of the existing DDR SmartConnect. One AXI4-Lite slave (`s_axil`) hangs off the existing AXI-Lite
SmartConnect. Everything new runs on the MIG `ui_clk` (333.33 MHz, 3.000 ns); there is no new clock crossing in
our RTL (section 5).

## 2. Weight read path

### 2.1 Region and stream

A job's weights are one contiguous region `[W_BASE, W_BASE + W_LEN)` in DDR4, written by the host in the
interleaved order of `m1-design.md` (group, super-block, row; R = 4; zero padding rows). Rules checked by the
engine at start (violations set `ERR_CFG` and the job does not run):

- `W_BASE` is 4 KiB aligned (the repack already aligns each matrix to 4 KiB).
- `W_LEN == GROUPS * 4 * NB * 136`. The block count is then a multiple of 4, so `W_LEN` is a multiple of
  544 bytes = 17 beats, and the beat count is `W_LEN / 32`.
- `W_BASE + W_LEN <= 2^31` (inside the 2 GB DDR4).

The reader drives `s_axis_w_tlast` on beat `W_LEN/32 - 1`; `fwe_dot_top` already flags a mismatch in
`err_align`.

### 2.2 Bursts

- AXI4 INCR, `ARSIZE = 5` (32 bytes), `ARBURST = INCR`, `ARID = 0`, `ARCACHE = 0011`, `ARPROT = 000`.
- Burst length `BURST = 64` beats (2 KiB). Each burst is `min(BURST, beats left, beats to the next 4 KiB
  boundary)`. With a 4 KiB-aligned base and a power-of-two burst, every burst except the last is a full 2 KiB and
  never crosses a 4 KiB boundary; the boundary term is still computed so the rule holds for any base.
- Why not 128-beat (4 KiB) bursts: the read FIFO (512 beats) then holds only 4 of them, and a burst that has to be
  fully reserved before it is issued makes the last one of each window wait. 64 beats gives up to 8 outstanding
  with the same FIFO. Both are parameters; the counters in section 4 say which is better on the board.

### 2.3 Outstanding reads and backpressure

The MIG read latency at `ui_clk` is several tens of cycles, plus the SmartConnect pipeline, plus refresh
(tRFC about 350 ns, about 117 cycles, every 7.8 us). At one beat per cycle the reader must therefore keep more
than one burst in flight. The rule:

- The reader owns a 512 x 256-bit FIFO (`rd_fifo`, 4 RAMB36, our own SV, no IP).
- It issues an AR only when `fifo_count + beats_in_flight + this_burst <= 512`. So R data always has room and
  `RREADY` is held high: the reader never backpressures the interconnect (which XDMA shares).
- With 64-beat bursts this allows up to 8 bursts (512 beats, about 1.5 us of data) in flight, far more than the
  latency needs; the extra depth only matters while the engine itself stalls (result credit).
- One ID, in order: R beats arrive in AR order, so the reader only counts beats; no reordering logic.
- `RRESP != OKAY` on any beat sets `ERR_AXI` (sticky); the data still flows so the job ends normally.

Expected rate: peak 10.67 GB/s (32 bytes x 333.33 MHz); refresh costs about 4.5%, bank and page changes a few
percent more on a purely sequential stream. Plan on 9.5 to 10 GB/s; `m1-design.md` budgets 9. The engine
accepts one beat per cycle in steady state (simulation, `m1-rtl-architecture.md` 10.3), so DDR sets the rate.

## 3. Activations and results

### 3.1 Activation load: H2C into a DDR4 scratch area, then the engine copies

**Decision: H2C DMA into DDR4, then the engine's read master copies it into `act_buf`.** AXI-Lite writes into
`act_buf` are rejected for three reasons:

- Size. Per call the activation is 5,200 bytes for K = 5120 and 17,680 bytes for K = 17408 (`ffn_down`); as
  32-bit AXI-Lite writes that is 1,300 to 4,420 single-beat transactions. The XDMA AXI-Lite master handles one
  transaction at a time through a SmartConnect clock crossing, so even posted writes cost on the order of
  100 ns or more each, which is 0.1 to 0.5 ms per call against a 0.6 ms matvec. One H2C descriptor moves the same
  bytes in a few microseconds of wire time plus a fixed per-call driver cost.
- Space. `act_buf` after step W1 is 2 x 32 KiB of qs; it does not fit a 32 KiB BAR at all, and growing the BAR
  changes the PCIe config the shell is proven with.
- Clocking. The copy runs in `ui_clk`, so `act_buf` stays single-clock (closes the clock-crossing open point of
  `m1-rtl-architecture.md` section 9).

The decision is confirmed by measurement before the build (test P0 in section 8): if a 6 KiB H2C call costs more
than the same bytes as AXI-Lite writes, reopen it. The H2C cost depends on the XDMA driver mode, so P0 measures
both interrupt mode and `poll_mode=1`.

**DDR layout of one activation** (host repack of `block_q8_K[nb]`; `bsums` dropped):

| Offset | Size | Content |
|---|---|---|
| 0 | `256 * nb` | int8 qs, element order as in the model (super-block j at `256*j`) |
| `256 * nb` | `4 * nb`, padded to 32 bytes | fp32 `d` per super-block |

`ACT_BASE` is 32-byte aligned (the host uses 4 KiB). Beats: `8*nb + ceil(nb/8)`; 163 beats for K = 5120, 553
for K = 17408. The copy is about 0.5 to 2 us, under 1% of a matvec.

**Copy into `act_buf`:** all R data goes through `rd_fifo`; a demux after the FIFO sends the activation beats to
`act_load`, which pairs beats `2e` (bits 255:0) and `2e+1` (bits 511:256) into `act_wr_data` for entry `e`
(`act_wr_addr = e`, which is `4*j + c` because 64 bytes = one 64-element chunk), then writes the scale beats one
fp32 per cycle through the `wd` port (8 cycles per scale beat, at most 16 beats). It writes the half selected by
`ACT_SEL`. The weight stream starts only after the last activation write, so `fwe_dot_top` never reads a
half-loaded buffer.

`gate` and `up` share one activation: the host sets `LOAD_ACT` on the first of the two jobs only. The ping-pong
halves let the host keep two activations resident (for example the FFN input and the attention input) without
reloading.

### 3.2 Results: written to a DDR4 result area, read back with C2H

`fwe_wr` drains `m_axis_res` (`m_axis_res_tready` high whenever its packing register and W channel allow),
packs 8 fp32 rows per 256-bit beat (row `8b + i` in bits `32i+31 : 32i`), and writes them at
`RES_BASE + 4 * row` with 16-beat (512-byte) INCR bursts. A burst is issued when 16 beats are packed or the
job's `tlast` row has been packed; the last beat uses `WSTRB` for a half-full beat (row counts are multiples of
4). `RES_BASE` is 4 KiB aligned, so 512-byte bursts never cross a 4 KiB boundary. `BRESP != OKAY` sets
`ERR_AXI`.

`DONE` is raised only after `fwe_dot_top` has signalled `done`, every result row has been written, **and every
write response has returned**. The host reads results only after `DONE`, so it never sees a partial row set.
(The MIG returns `BRESP` once the controller has accepted the write; the host's C2H read is issued at least one
PCIe round trip later. The bit-exact compare in every hardware test would catch an ordering problem.)

AXI-Lite reads are rejected for results: each is a non-posted round trip (about 1 us), and an FFN slice returns
2,264 rows per call. C2H moves 9 KiB in one descriptor.

Results per call: 9,056 bytes for an `ffn_up` slice of 2,264 rows, 2,672 bytes for an `ffn_down` slice of 668
rows.

### 3.3 Host DDR4 map (host convention; the engine only uses the registers)

| Range | Use |
|---|---|
| `0x0000_0000 .. 0x7FEF_FFFF` | weight slices, each matrix 4 KiB aligned |
| `0x7FF0_0000`, `0x7FF4_0000` | activation slots 0 and 1 — widened to 256 KiB each in M2 (`docs/m2-kcolumn.md`); the largest region, K = 4 with NB = 128, is 133,120 B |
| `0x7FF8_0000`, `0x7FFC_0000` | result slots 0 and 1 (256 KiB each); since M2 a job's result region is rows × K fp32 results — 65,536 results per slot, i.e. 16,384 rows at K = 4 |

## 4. Control and status registers

Segment at BAR0 + 0x6000, 8 KiB; registers are 32-bit, offsets relative to the segment. Writes to read-only
registers are ignored; unmapped offsets read 0 with `OKAY` (no `SLVERR`, so a stray read cannot wedge the host).

| Offset | Name | Access | Meaning |
|---|---|---|---|
| 0x000 | `ID` | RO | `0x46574531` ("FWE1") |
| 0x004 | `PARAMS` | RO | [7:0] R, [15:8] LAT, [23:16] log2 FDEPTH, [31:24] NB_MAX (128 after W1) |
| 0x008 | `CTRL` | WO | bit0 `START` (pulse); bit1 `LOAD_ACT` (with `START`: copy the activation first); bit2 `CLEAR` (clear `DONE` and the sticky errors; ignored while busy) |
| 0x00C | `STATUS` | RO | bit0 `BUSY`, bit1 `DONE` (sticky until the next `START` or `CLEAR`), bit2 `ERR_SPECIAL`, bit3 `ERR_ALIGN`, bit4 `ERR_INTERNAL`, bit5 `ERR_AXI`, bit6 `ERR_CFG`, bit7 `ERR_STRAY` (sticky until `CLEAR`, see below); [11:8] phase (0 idle, 1 activation, 2 weights, 3 drain); [31:16] low 16 bits of `JOB_SEQ` of the job that set `DONE` |
| 0x010 | `W_BASE` | RW | weight region byte address, 4 KiB aligned |
| 0x014 | `W_LEN` | RW | weight region bytes, must equal `GROUPS * 4 * NB * 136` |
| 0x018 | `NB` | RW | super-blocks per row, 1..NB_MAX (`cfg_nb`) |
| 0x01C | `GROUPS` | RW | row groups of 4 (`cfg_groups`), 1..65535 |
| 0x020 | `ACT_SEL` | RW | bit0: `act_buf` half used by the job and written by `LOAD_ACT` |
| 0x024 | `ACT_BASE` | RW | activation byte address, 32-byte aligned |
| 0x028 | `ACT_NB` | RW | super-blocks to copy with `LOAD_ACT`, at least `NB` (normally `NB`) |
| 0x02C | `RES_BASE` | RW | result byte address, 4 KiB aligned |
| 0x030 | `JOB_SEQ` | RW | host tag, echoed in `STATUS` |
| 0x034 | `SCRATCH` | RW | no effect; for AXI-Lite timing tests |
| 0x040 | `CYC_TOTAL` | RO | `START` to `DONE` |
| 0x044 | `CYC_ACT` | RO | cycles in the activation phase (copy start to last `act_buf` write) |
| 0x048 | `CYC_W` | RO | first weight AR to last weight beat accepted by the engine |
| 0x04C | `BEATS_W` | RO | weight beats accepted by the engine |
| 0x050 | `STALL_DDR` | RO | weight phase, after the first weight beat is accepted: `rd_fifo` empty (whether or not the engine is ready) |
| 0x054 | `STALL_OUT` | RO | weight phase, after the first weight beat is accepted: `rd_fifo` not empty but the engine not ready (result credit or realign) |
| 0x058 | `RD_LAT_FIRST` | RO | first weight AR to its first R beat |
| 0x05C | `OUTST_MAX` | RO | most read beats in flight at once |
| 0x060 | `ROWS_WR` | RO | result rows written (since M2: fp32 results written, rows × K; `docs/m2-kcolumn.md`) |
| 0x064 | `CYC_DRAIN` | RO | last weight beat to `DONE` |
| 0x070 | `FREE_LO` | RO | free-running 64-bit `ui_clk` counter, low word (reading it latches the high word) |
| 0x074 | `FREE_HI` | RO | latched high word |

Per-job counters are 32-bit, cleared by `START` (they wrap after 12.9 s, far beyond any job).

Derived numbers the host prints:

- Engine read bandwidth: `W_LEN / (CYC_W * 3.0 ns)`.
- DDR delivery efficiency: `BEATS_W / CYC_W` (1.0 = one beat every cycle).
- Where the time went: `CYC_W ~ BEATS_W + STALL_DDR + STALL_OUT + RD_LAT_FIRST` (cycles where both sides wait are
  counted once, in `STALL_DDR`).

The start sequence mirrors `fwe_dot_top`: `START` is accepted only when `BUSY` is low and `ERR_CFG` checks pass;
otherwise `ERR_CFG` is set and `DONE` is raised immediately (with no AXI traffic), so a host that polls `DONE` never
hangs on a bad configuration. There is no abort: a job always runs to its last beat.

**Recovery after a hang is a reprogram, not the DDR4 reset.** The DDR4 software reset (GPIO at BAR0 + 0x4000,
bit 0) resets the MIG, `ui_clk` logic and the engine, but not the two SmartConnects (`axi_smc`, `axi_smc_1`),
which are reset only by XDMA's `axi_aresetn`. If the engine is reset with reads or writes in flight, the MIG's
answers to them are lost, `axi_smc` waits for them forever and XDMA's own H2C/C2H to DDR4 hang behind it. The
DDR4 reset is therefore safe only while the engine is idle (`BUSY` low). After a real hang: `rmmod xdma`,
reprogram over JTAG, PCIe rescan, `insmod xdma.ko`, then reload the weights (DDR4 contents are not kept; 2 GB at
3.4 GB/s is about 0.6 s). `fwe-test` prints this on a timeout.

Defences in the RTL against what a reset can leave behind:

- An R beat that arrives while no read is outstanding is dropped (not pushed into the read FIFO) and an R beat
  or B response with nothing outstanding sets the sticky `ERR_STRAY` (STATUS bit 7). `START` does not clear it;
  `CLEAR` does. A stray B no longer wraps the writer's response count (which would hang the next job).
  Outstanding reads and writes are counted from the `AR` / `AW` handshake, not from when the address is
  presented: a stray beat that arrives while the job's first address still waits for `ARREADY` / `AWREADY` is
  dropped too, instead of being taken as the job's data or as its write response (which would let `DONE` rise
  before the real `BRESP`).
- `RLAST` is checked against the length of each issued burst (a 32-entry queue of `ARLEN`, which also caps the
  reads in flight at 32 bursts); a mismatch sets `ERR_INTERNAL`.
- The AXI-Lite slave's ready signals are low while the engine is in reset, so a register access during the
  DDR4 reset waits instead of being accepted and lost (which would stall the BAR0 access for good).
- `CHK3` also refuses (`ERR_CFG`) a result region that overlaps the job's weight region or, with `LOAD_ACT`,
  its activation region: the writer runs while weight reads are still issued and AR and AW are not ordered.
- The dot core reads `NB` activation super-blocks, so `CHK3` refuses a job whose activation does not cover them:
  `ACT_NB < NB` with `LOAD_ACT`, or, without it, more than the selected half last loaded (nothing after reset). A
  partial or missing load would otherwise run on stale or uninitialized blocks without an error.

The host's `DONE` poll waits for `DONE`, `BUSY` low **and** the job's own sequence number in STATUS[31:16]: the
previous job's `DONE` stays set until `START` is processed, and `axi_smc_1` may deliver the STATUS read before
the CTRL write. The host starts its sequence numbers after the one the engine last echoed.

## 5. Clocks and resets

- **`ui_clk` everywhere.** The engine, its AXI master, its AXI-Lite slave and the counters run on
  `ddr4_0/c0_ddr4_ui_clk`. The DDR SmartConnect (`axi_smc`) already has `aclk1 = ui_clk` for the MIG side, so the
  new `S01` port is synchronous to `M00`: no crossing on the weight path. The AXI-Lite SmartConnect (`axi_smc_1`)
  gets a third clock `aclk2 = ui_clk`; the crossing from XDMA's `axi_aclk` (250 MHz) happens inside it, as it
  already does for the 100 MHz `clk_wiz` peripherals.
- **Reset**: `fwe_0/aresetn = rst_ddr4_0_333M/peripheral_aresetn` (already drives the MIG AXI reset), inverted to
  the active-high `rst` of the existing RTL inside the wrapper. It follows `c0_ddr4_ui_clk_sync_rst`, so the DDR
  software reset GPIO also resets the engine.
- **No new XDC.** Our logic is single-clock; SmartConnect brings its own crossing constraints.
- Timing: the blocks of `fwe_dot_top` close at 3.0 ns out of context with +0.93 ns or better; the new logic
  (counters, address compare, 256-bit FIFO, pack register) is shallow. The open risk is routing near the MIG and
  XDMA; the build reports it.

## 6. Adding the RTL to the block design

### 6.1 Module reference, not packaged IP

The fpga_sio design already uses module references (`usr_accesse2_read`, `AXI_DNA_v1_0`), so the build stays one
Tcl script with no IP repository to keep in sync. A module reference's top must be Verilog or VHDL (SystemVerilog
is allowed below it), so the top is a thin Verilog-2001 file:

- `hw/rtl/fwe_axi_wrap.v`: flat ports only, instantiates `fwe_axi_top`. Port names follow the AXI naming that IP
  Integrator infers interfaces from: `m_axi_awaddr`, `m_axi_awlen`, ..., `m_axi_rready` (interface `m_axi`) and
  `s_axil_awaddr`, ..., `s_axil_rready` (interface `s_axil`). `clk` carries
  `X_INTERFACE_PARAMETER "ASSOCIATED_BUSIF m_axi:s_axil, ASSOCIATED_RESET aresetn"`; `aresetn` carries
  `POLARITY ACTIVE_LOW`. Data 256 bits, address 32 bits, no ID (`m_axi`); AXI-Lite 13-bit address. Every AXI
  port carries `X_INTERFACE_INFO`, and each interface declares its parameters (`m_axi`: 32 reads and 8 writes
  outstanding, bursts up to 128). Without them IP Integrator warns that the cell sits between two SmartConnects and
  cannot configure itself, and the SmartConnect port is sized from defaults.
- `hw/rtl/fwe_axi_top.sv`: `fwe_regs`, `fwe_rd`, `rd_fifo`, `act_load`, `fwe_wr`, counters, `fwe_dot_top`.

### 6.2 Build script

`hw/shell/build_fwe.tcl` in this repo (the private bring-up script stays as it is). Usage, from an empty build
directory:
`vivado -mode batch -nojournal -source hw/shell/build_fwe.tcl -tclargs <fpga_sio checkout> <this repo> [jobs] [full|validate]`.
It sources `create_project.tcl` as the proven `build-ddr4-2666/build.tcl` does, sets the MIG `TimePeriod 750` and
`InputClockPeriod 10000` in one call, adds `hw/rtl/*.sv` and `*.v`, sets `NUM_SI 2` on `axi_smc` and `NUM_MI 6`,
`NUM_CLKS 3` on `axi_smc_1`, creates `fwe_0`, connects it, reassigns the addresses (GPIO 1 to 4 KiB, engine at
0x6000), validates and saves the block design, prints the address map (`BUILDNOTE MAP` lines) and the engine's
interface parameters. `validate` stops there; `full` (default) then runs implementation to bitstream with
`-jobs` (1 by default) and writes `timing.rpt`, `util.rpt` and `util_hier.rpt`.

Notes:

- The top-level ports of the block design do not change, so the existing wrapper from `create_project.tcl`
  stays valid; no new pin constraints.
- `reg0` is the default segment name IP Integrator gives an inferred AXI-Lite slave; the `BUILDNOTE LITE` lines
  print the final map so a renamed segment shows up in the log, and `validate_bd_design` fails on an overlap.
- The glob takes `hw/rtl/` only; testbenches live in `hw/sim/` and never enter the build.
- The build runs only under the box's RAM rules (flock, 27 GB cgroup, 1 job). With 2 jobs, the DDR4 and XDMA IP
  syntheses can overlap, each with up to 7 processes of 2.4-4.6 GB; one build hit the 27 GB cap that way and was
  OOM-killed after 4 minutes. With 1 job the build takes about 23 minutes. The BASIC licence has no incremental
  compile, so every build is a full run.

## 7. Simulation before the build

A new bench `hw/sim/tb_fwe_axi.sv` drives `fwe_axi_top` through its AXI-Lite port and connects `m_axi` to an
SV AXI slave memory model:

- Memory preloaded with the refgen jobs (`<name>.w.hex` at a 4 KiB-aligned `W_BASE`, activations converted to the
  section 3.1 layout at `ACT_BASE`).
- Model behaviour: random read latency 20 to 200 cycles, random `RVALID` gaps, `ARREADY`/`AWREADY`/`WREADY` random
  low, `BVALID` delayed; it asserts that no burst crosses 4 KiB, that `ARSIZE`, `ARBURST` and `WSTRB` are as
  specified, and that `RREADY` never drops while the reader is within its credit.
- Checks: every result row read back from the model's result area is bit-identical to the AVX2 expectation;
  `STATUS` bits; `DONE` only after the last `BRESP`; `ERR_CFG` for a bad `W_LEN`, unaligned bases and `NB = 0`;
  counters consistent (`BEATS_W == W_LEN/32`); back-to-back jobs with and without `LOAD_ACT`, both act halves.
- Plus the new K = 17408 job (68 super-blocks) and one at `NB_MAX`, after step W1.

Pass = all jobs bit-exact under at least two seeds and two latency profiles, inside the 4 GiB sim cap.

## 8. Host test program

`host/fwe-test/fwe_test.cpp`, built like refgen against the llama.cpp fork's `libggml-cpu` and `libggml-base`
(x86, AVX2). The refgen job generation is split into `host/refgen/refgen_core.{h,cpp}` so both programs build
the same jobs (quantize with ggml, repack R = 4 with padding, expected values from the dispatched
`ggml_vec_dot_iq4_xs_q8_K`).

Device access through the XDMA driver's character devices:

- registers: `mmap` of `/dev/xdma0_user` (32 KiB), `volatile uint32_t *` at offset 0x6000;
- weights and activations: `pwrite` on `/dev/xdma0_h2c_0` with the DDR address as the file offset;
- results: `pread` on `/dev/xdma0_c2h_0` at `RES_BASE`.

One call:

```
pwrite(h2c, act_blob, act_bytes, ACT_SLOT)          // skipped when the activation is already resident
regs: W_BASE, W_LEN, NB, GROUPS, ACT_SEL, ACT_BASE, ACT_NB, RES_BASE, JOB_SEQ   // posted writes
regs: CTRL = START | LOAD_ACT                        // posted
poll STATUS until DONE                               // non-posted reads, about 1 us each
pread(c2h, rows, rows_real * 4, RES_SLOT)
```

Modes of `host/fwe-test/fwe_test` (`make` in `host/fwe-test`, `LLAMA=` points at the llama.cpp build): `probe`
(P0), `id` (H0), `refgen [seed]` (H1), `stress [jobs] [seed]` (H2), `bw [MiB] [calls]` (H4, plus the FFN slice
shapes with per-call timing). `id` refuses to write when the engine's ID does not answer, because on the base shell
0x6000 lies inside the DDR4 reset GPIO's 16 KiB range. H3 (GGUF slices) and H5 (token sequence) are not written
yet.

### 8.1 Test sequence

| Id | When | What | Pass |
|---|---|---|---|
| P0 | before the build, on the current shell bitstream | Per-call costs: H2C `pwrite` of 64 B, 6 KiB, 18 KiB and 1 MiB to the scratch area; C2H `pread` of 9 KiB; 1,536 posted AXI-Lite writes to GPIO 0 data at BAR0 + 0x2000 (all-input GPIO, writes have no effect) closed by one read; single AXI-Lite read latency. Each 1,000 times, median and p99, in interrupt mode and with `insmod xdma.ko poll_mode=1`. **Never write BAR0 + 0x4000 (DDR4 reset).** | Numbers recorded in this doc; confirms or reopens section 3.1 |
| H0 | after programming | `ID`, `PARAMS`, `SCRATCH` read/write; DDR4 calibration (GPIO bit 3, `CAL_ERROR_MSG` over JTAG); the existing 2 GB write/readback still 0 bytes different | all match |
| H1 | | The refgen job set (7 jobs plus K = 17408), two seeds | every row bit-identical to AVX2, no error bits |
| H2 | | Random stress: 1,000 jobs with random `NB` (1..NB_MAX), `GROUPS`, bases, act half, `LOAD_ACT` on/off, back to back | bit-exact, `BEATS_W` correct |
| H3 | | GGUF slices: open the model with ggml's `gguf` API, take an IQ4_XS tensor (for example `blk.20.ffn_up.weight`), rows `[r0, r0 + n)`, repack and load; activation from `quantize_row_q8_K` of a random or recorded hidden state | bit-exact against `ggml_vec_dot_iq4_xs_q8_K` on the same rows |
| H4 | | Bandwidth: one large job (about 1 GB) and the FFN slice shapes; print GB/s, `BEATS_W / CYC_W`, stall counters, `RD_LAT_FIRST`, `OUTST_MAX`; repeat with `BURST` 64 and 128 if a second build is worth it | at least 9 GB/s on the large job |
| H5 | | Token-equivalent: load the FPGA share (rows chosen by the bandwidth ratio, about 13%) of every IQ4_XS `ffn_gate`, `ffn_up`, `ffn_down` and attention projection that fits in 2 GB, then run one token's call sequence with real shapes and the activation reuse of section 3.1, 100 times | report below |

Only IQ4_XS tensors go to the FPGA; the UD mix keeps some tensors in other types, which stay on the CPU.

### 8.2 What H5 reports

- `T_fpga`: wall time of one token's FPGA calls, split into engine time (sum of `CYC_TOTAL`) and host overhead
  (the rest: syscalls, DMA setup, polling).
- `B_fpga`: weight bytes the FPGA read for that token; effective rate `B_fpga / T_fpga` against the engine-only
  rate.
- Per-call overhead median and p99, and the number of calls per token.
- Token-equivalent speed-up, assuming the CPU runs its share in parallel at the measured CPU rate `G_cpu` (about
  62 GB/s, from the lab profile) on bytes `B_cpu`: matmul time per token `max(B_cpu / G_cpu, T_fpga)` against
  `(B_cpu + B_fpga) / G_cpu` without the FPGA, then tokens/s with the non-matmul time of the baseline profile
  added back. This is an estimate until the llama.cpp hook (step 5) measures real decode.

Budget for the overhead: about 200 calls per token at 20 to 40 us each is 4 to 8 ms against roughly 210 ms of
decode. If P0 or H5 shows more, the next step is a job list in DDR (one `START` runs several jobs, for example
`gate` and `up` with one activation), not a different transport.

## 9. Work order

| Step | What | Where | State |
|---|---|---|---|
| W1 | `act_buf` and `cfg_nb` to 128 super-blocks; refgen K = 17408 job; rerun `run_all.sh` | RTL, sim | done |
| W2 | `fwe_axi_top` (regs, reader, FIFO, act copy, result writer, counters), `fwe_axi_wrap.v` | RTL | done |
| W3 | `tb_fwe_axi.sv` with the AXI memory model, section 7 | sim | done, passes |
| W4 | Out-of-context synthesis of `fwe_axi_top` at 3.0 ns (as `hw/syn/ooc_synth.tcl`) | box, 4 GiB cap if it fits, else in the build slot | not run |
| W5 | Host cost probe (test P0) on the current shell | box | program written, not run |
| W6 | `hw/shell/build_fwe.tcl` full build, timing and utilization | box, RAM lock, 27 GB, `-jobs 2` | script written, `validate` passes |
| W7 | `host/fwe-test`, tests H0 to H5 | box | H0 to H2 and H4 written; H3, H5 not yet |

Results go back into this document (section 10) as they are measured.

## 10. Measurements

### 10.1 Simulation (XSIM 2026.1, 4 GiB cap)

`hw/sim/run_all.sh` runs the existing benches and then `tb_fwe_axi` three times. Every run passes bit-exact
against the AVX2 kernel, 39 jobs and 1,696 rows per run: 9 refgen jobs (including K = 17408, 68 super-blocks, and
K = 32768, 128 super-blocks) with `LOAD_ACT` and again from the resident activation, two activations resident in the
two halves, a 1,024-row job at the top of DDR4, 16 refused configurations (`ERR_CFG` with no AXI traffic), `CLEAR`,
`START` while busy, and the error paths, each followed by a clean job: stray R and B beats (also while the job's
first AR or AW is held), a wrong `RLAST`, `SLVERR` on the activation, the weights and the last write response
(`ERR_AXI`), and a NaN activation scale (`ERR_SPECIAL`).

| Profile | Burst | Weight beats per cycle, streaming | Note |
|---|---|---|---|
| latency 20..200, 20% RVALID gaps, 30% ready stalls | 64 | 0.80 to 0.81 | the model supplies at most 0.8 |
| latency 100..400, 40% gaps | 48 | 0.60 | bursts cut at every 4 KiB boundary |
| latency 30..60, no gaps, no stalls | 64 | **1.000** | `STALL_DDR = STALL_OUT = 0` |

Also passed with 16- and 128-beat bursts. Four deliberate RTL faults were each caught: ignoring the 4 KiB rule,
`DONE` before the last `BRESP`, swapped activation halves, and a full `WSTRB` on a partial last beat. The RTL before
the handshake-counted responses and the activation length check fails the five cases added with them.

`CYC_W` includes the wait behind the activation copy when `LOAD_ACT` is set (the weight reads queue behind 553
activation beats for K = 17408), so per-job `BEATS_W / CYC_W` is lower than the streaming rate; the host should
use `BEATS_W / (BEATS_W + STALL_DDR + STALL_OUT)` for the streaming rate and `RD_LAT_FIRST` for the start cost.

### 10.2 Vivado checks (no synthesis)

- `build_fwe.tcl validate`: the block design validates; map: QSPI 0x0000, SYSMON 0x1000, GPIO 0 0x2000, DNA
  0x3000, GPIO 1 0x4000 (4 KiB), engine 0x6000 (8 KiB, segment `fwe_0/s_axil/reg0`); `fwe_0/m_axi` sees DDR4 at
  0 (2 GiB). The engine's clock propagates as 333.25 MHz in the `ui_clk` domain.
- `hw/syn/rtl_elab.tcl`: `fwe_axi_wrap` elaborates in Vivado synthesis with no errors.

## 11. Hardware results (2026-12-09)

First full build (Vivado 2026.1, `hw/shell/build_fwe.tcl`, 2 jobs): timing met at 333 MHz on the first try,
WNS +0.117 ns, WHS +0.010 ns. Utilization: 58,851 LUTs (27%), 94 block RAM tiles (20%), 34 DSPs (2%).
MIG calibrated at DDR4-2666 with DQS gate tracking running. Loaded over JTAG with the hot-plug reload recipe.

Rebuilt with the handshake-counted stray responses and the activation length checks (1 job): WNS +0.191 ns,
WHS +0.010 ns. The engine grows by 9 LUTs and 35 registers (`fwe_0`: 19,144 LUTs, 14,648 registers); the total
LUT count stays at 58,851. After reloading, H0, H1, H2 and both H4 rows gave the same results as the table below:
the same job, row and mismatch counts, 7.66 GB/s and 0.719 beats per cycle on the 1 GiB stream, and call
medians of 923.5 us (`ffn_up`) and 925.9 us (`ffn_down`).

| test | result |
|---|---|
| H0 bring-up (`fwe_test id`) | ID/PARAMS read back (R=4, LAT=13, FDEPTH=512, NB_MAX=128), PASS |
| H1 refgen jobs, ggml AVX2 reference | 18 jobs, 344 rows, 0 mismatches, PASS (K = 256 ... 32768, incl. ffn_down K = 17408) |
| H2 random stress, seed 777 | 1,000 jobs, 34,756 rows, 313.7 MB of weights, 0 mismatches, PASS |
| H4 1 GiB stream (116,104 rows x K = 17408) | 7.66 GB/s, 0.719 beats/cycle, 0 mismatches, PASS |
| H4 27B-sized calls (ffn_up 2264 rows x 5120, ffn_down 668 rows x 17408), 20 calls each | engine ~810 us, call median ~925 us, host overhead ~117 us |

What the counters say:
- The engine itself never stalls on its output (`stall_out` 0). About 28% of cycles wait on DDR4 (`stall_ddr`):
  the read path delivers 0.72 beats per cycle against a 1.0 beat/cycle pipeline. That is the MIG's sustained read
  efficiency on this 32-bit interface with 2 KiB bursts and a single read ID; it is the next bottleneck inside the
  card (candidates: longer bursts, more read IDs / bank-interleaved address order, refresh scheduling).
- Host overhead per call (~117 us, mostly XDMA descriptor setup and completion) is ~13% of a 27B-sized call. At
  ~200 offloaded matmuls per token that is ~23 ms per token; batching several matrices per job or a command queue
  in DDR4 removes most of it.
- Small jobs (a few groups) run at 4-5 GB/s because the fixed start/drain cost (~130 cycles drain, first-read
  latency ~80-600 cycles) is not amortized.
