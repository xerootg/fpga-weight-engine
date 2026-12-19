# M4: BAR0 MIG diagnostic counters and 9.86 GB/s DDR4 read efficiency

Written 2026-12-19. Two changes on the KU5P board (2 GiB DDR4-2666 on a 32-bit bus, 10.66 GB/s theoretical peak,
`ui_clk` = 333.25 MHz):

1. **Host-readable BAR0 diagnostic counters** (`0x0A0..0x124` in the engine register bank, BAR0 + `0x6000`)
   covering both the engine's AXI4 read master (`fwe_0/m_axi`) and a registered 40-bit tap out of `ddr4_0`
   (`ddr4_0/dbg_bus` -> `fwe_0/mig_dbg`) across the MIG's AXI slave, Native UI, and memory controller (`mc`)
   arbiters and group FSMs. No JTAG ILA is required while the engine streams.
2. **Root-cause fix for the 27% DDR4 stall:** rewiring `axi_smc` so its primary clock (`aclk` = `swbd_aclk`,
   the internal 256-bit SmartConnect switchboard clock) is `ddr4_0/c0_ddr4_ui_clk` (333.25 MHz) instead of
   `xdma_0/axi_aclk` (250 MHz). On the 1 GiB H4 stream (`fwe_test bw 1024 20`), sustained weight bandwidth rises
   from **7.80 GB/s (0.731 beats/cycle, 73.1% of peak)** to **9.86 GB/s (0.925 beats/cycle, 92.5% of peak)**,
   resident first-beat read latency drops from **71–78 cycles to 46 cycles**, queued H5b throughput rises from
   **13.5k to 16.8k jobs/s** (**7.52–7.74 GB/s** to **9.33–9.70 GB/s** wall-clock), and every board test (H0–H5)
   passes bit-exact (`0` mismatches).

All numbers below are measured on hardware unless marked otherwise.

## 1. BAR0 diagnostic counters and MIG `dbg_bus` tap

In M3 ([m3-pipelined-engine.md](m3-pipelined-engine.md)), setting `CONFIG.C0.DDR4_Ordering = Strict` and deepening
`ddr4_v2_2_axi_r_channel.sv` (`P_DEPTH` 30 -> 62, `P_D_DEPTH` 32 -> 64) moved H4 from 7.66 to 7.80 GB/s
(0.719 to 0.731 beats/cycle), leaving a 26.9% stall whose cause was unknown. Suspects were the MIG controller's
per-group command queues (`TXN_FIFO_DEPTH = 4`, `CAS_FIFO_DEPTH = 4`), `ROW_COLUMN_BANK` bank-group mapping on
x16 parts (`BANK_GROUP_WIDTH = 1`), `STRICT` head-of-line CAS blocking, or refresh drain.

To measure all of those simultaneously during a live 1 GiB H4 stream without holding JTAG in Vivado Hardware
Manager, `build_fwe.tcl` connects `ddr4_0/dbg_bus` to `fwe_0/mig_dbg` and applies three exact-match registered
patches to the generated MIG RTL (`ddr4_v2_2_mc.sv`, `*_ddr4_mem_intfc.sv`, `*_ddr4.sv`, verified post-synthesis
against `*_ddr4_0_0.vds` alongside the M3 `r_channel` patch):

- `mig_dbg[0]` = `1'b1` (`mig_dbg[39:32]` = `8'hA5`, so `MIG_STATUS` at `0x0BC` reads `0x0000A501` when live and
  `0` when tied off)
- `mig_dbg[1]` = `c0_ddr4_app_en`, `mig_dbg[2]` = `c0_ddr4_app_rdy`, `mig_dbg[3]` = `(c0_ddr4_app_cmd == 3'b001)`,
  `mig_dbg[4]` = `app_en & app_rdy & (app_cmd == 3'b001)`, `mig_dbg[5]` = `c0_ddr4_app_rd_data_valid`
- `mig_dbg[6]` = `c0_ddr4_s_axi_arvalid`, `mig_dbg[7]` = `c0_ddr4_s_axi_arready`
- `mig_dbg[11:8]` = `grAccept[3:0] & {4{useAdr}}` (per-group-FSM command accepts)
- `mig_dbg[12]` = `|txn_fifo_full`, `mig_dbg[13]` = `|cas_fifo_full`, `mig_dbg[27:24]` = `txn_fifo_full[3:0]`,
  `mig_dbg[31:28]` = `cas_fifo_full[3:0]`
- `mig_dbg[14]` = `refReq`, `mig_dbg[15]` = `per_cas_block_req | (|per_rd_req_vec)` (periodic DQS tracking reads)
- `mig_dbg[16]` = `rdCAS`, `mig_dbg[17]` = `winRead & ~tranSentC` (`tCCD_L` / `mc_ctl` CAS block),
  `mig_dbg[18]` = `winAct`, `mig_dbg[19]` = `preIss`, `mig_dbg[20]` = `win_group_cas[0]` (`BG0` vs `BG1`),
  `mig_dbg[21]` = `|actReq`, `mig_dbg[22]` = `|preReq`, `mig_dbg[23]` = `(|rdReq) & ~winRead` (`STRICT`
  head-of-line CAS block)

All signals are registered on `c0_div_clk` (`c0_ddr4_ui_clk`, 333.25 MHz) inside `ddr4_0` and registered twice
more inside `fwe_axi_top.sv` before counter accumulation during `w_cyc_on` (the weight-streaming window of a job
or batch, cleared on `START` / `Q_CTRL.START` / `CLEAR`). In `hw/shell/build_fwe.tcl`, the read-only `dbg_bus`
tap patches apply regardless of `migfix=on|off` so `migfix=off` and `migfix=on` bitstreams expose identical BAR0
counters, and `validate` mode runs `generate_target all` and applies `patch_exact` before returning so generated
MIG RTL and patch anchors are verified prior to launching synthesis.

### BAR0 diagnostic register map (`0x0A0..0x124`, engine bank BAR0 + `0x6000`)

| Offset | Register | Description (accumulated while `w_cyc_on` is high) |
|---|---|---|
| `0x0A0..0x0A4` | `OUTST_SUM_LO/HI` | 64-bit sum of `m_axi` outstanding read beats per cycle (`OUTST_SUM / CYC_WEIGHT` = mean outstanding beats) |
| `0x0A8` | `AR_STALL` | Cycles with `m_axi_arvalid && !m_axi_arready` |
| `0x0AC` | `CREDIT_STALL` | Cycles where `fwe_axi_rd` has a burst length ready (`active && len_ok && !arvalid`) but waits on either the 512-beat read FIFO credit window (`used + len_q > DEPTH`) or the 32-entry burst-length queue (`lq_full`) |
| `0x0B0..0x0B8` | `R_GAP_CYC/CNT/MAX` | Total cycles, gap count, and max single gap with `!m_axi_rvalid` between the first and last weight beat |
| `0x0BC` | `MIG_STATUS` | `[0]` tap present, `[15:8]` signature `0xA5` (`0x0000A501` on board) |
| `0x0C0` | `MIG_RDY_LOW` | Cycles with `!app_rdy` |
| `0x0C4` | `MIG_CMD_ACC` | Commands accepted at Native UI (`app_en && app_rdy`) |
| `0x0C8` | `MIG_APP_STALL` | Cycles with `app_en && !app_rdy` |
| `0x0CC` | `MIG_SHIM_STARVE` | Cycles with `app_rdy && !app_en && !s_axi_arready` (MIG AXI shim holding an active `AR` burst while deasserting `app_en` despite `mc` ready) |
| `0x0D0` | `MIG_SAXI_IDLE` | Cycles with `app_rdy && !app_en && s_axi_arready && !s_axi_arvalid` |
| `0x0D4..0x0DC` | `MIG_RDV_GAP_CYC/CNT/MAX` | Total cycles, gap count, and max single gap with `!app_rd_data_valid` |
| `0x0E0` | `MIG_REF_CYC` | Cycles with `refReq` asserted (refresh drain + `tRFC`) |
| `0x0E4` | `MIG_PER_CYC` | Cycles with periodic read injection active (`per_cas_block_req \| per_rd_req_vec`) |
| `0x0E8` | `MIG_ACT_CNT` | DRAM `ACT` commands issued (`winAct`) |
| `0x0EC` | `MIG_CAS_STALL` | Cycles where CAS arbiter selected a read (`winRead`) but `mc_ctl` blocked `tranSentC` (`tCCD_L` / bus turnaround) |
| `0x0F0` | `MIG_HOL_STALL` | Cycles where a group FSM requested a read (`\|rdReq`) but `mc_arb_c` did not grant `winRead` (`STRICT` order head-of-line wait) |
| `0x0F4..0x0F8` | `MIG_BG0_CAS` / `MIG_BG1_CAS` | Read CAS commands issued to bank group 0 vs bank group 1 |
| `0x0FC..0x100` | `MIG_TXN_FULL` / `MIG_CAS_FULL` | Cycles with any group FSM asserting `txn_fifo_full` / `cas_fifo_full` |
| `0x104..0x110` | `MIG_FSM0..3_ACC` | Commands accepted into each of the four `mc_group` FSMs (`0..3`) |
| `0x114..0x11C` | `MIG_OUTST_SUM_LO/HI/MAX` | 64-bit sum and peak of reads in flight inside the MIG (`cmd_acc - rdv`) |
| `0x120` | `MIG_PRE_ACT_WAIT` | Cycles with `\|actReq \|\| \|preReq` (at least one group FSM waiting on precharge or activate) |
| `0x124` | `MIG_PRE_CNT` | Per-bank `PRE` commands issued (`preIss`) |

`host/fwe-test` prints `MIG_STATUS` in `H0` (`id`) and prints the `[large diag]` breakdown after each 1 GiB
pass in `H4` (`bw`). `hw/sim/tb_fwe_axi.sv` includes an `m4-tap` test driving synthetic `mig_dbg` patterns and
checking the BAR0 accumulators.

## 2. Diagnosis: why the stream was capped at 7.80 GB/s

The counter-only bitstream (`WNS = +0.044 ns`, `WHS = +0.010 ns`) passed H0–H5 bit-exact at the existing
7.80 GB/s (0.731 beats/cycle) rate and produced the following counts on the 1 GiB resident H4 stream
(`33,554,056` weight beats in `45,874,989` `ui_clk` cycles):

- **MIG Native UI (`app_en` / `app_rdy`):**
  - `cmd_acc` = `33,568,568` (**73.17%**)
  - `app_rdy_low` = `2,827,235` (**6.16%**, `app_stall` = `6.13%`)
  - `shim_starve` (`app_rdy && !app_en && !s_axi_arready`) = **`9,405,009` (20.50%)**
  - `saxi_idle` = `156` (**0.00%**)
  - `MIG outst` (`cmd_acc - rdv`) = **mean 14.6, max 27** (despite `P_DEPTH = 62`)
- **MIG Memory Controller (`mc`):**
  - `ref` = `2,330,223` (**5.08%**), `periodic` = `161,568` (**0.35%**), `cas_stall(tCCD_L)` = `139,953` (**0.31%**)
  - `BG0_CAS` = `16,777,028` (**36.57%**), `BG1_CAS` = `16,777,028` (**36.57%**)
  - `fsm_acc` = `[8,392,142, 8,392,142, 8,392,142, 8,392,142]` (exact 25% per group FSM)
- **Engine AXI4 master (`fwe_0/m_axi`):**
  - `outst` = mean `476.9` (max `512`), `r_gap` = `12,320,711` cycles (**26.86%**) across **`11,115,562` gaps**
    (mean **1.11 cycles**)

These numbers falsified every controller-side suspect at once:

1. **The DRAM controller was ready 93.84% of the time (`app_rdy_low = 6.16%`).** With `MEM_ADDR_ORDER =
   ROW_COLUMN_BANK` (`ddr4_v2_2_ui_cmd.sv`), `group = app_addr[3]` alternates `BG0` and `BG1` on every consecutive
   32-byte beat (`tCCD_S = 4 nCK = 1 ui_clk`, zero `tCCD_L` penalty), `group_fsm_select = {group, bank[0]}`
   rotates across all four `mc_group` FSMs (`0 -> 2 -> 1 -> 3`), and all 8 banks stay open across 1,024
   consecutive beats (32 KiB) before advancing a row.
2. **The 20.50% loss was `shim_starve`: `ddr4_v2_2_axi` held `app_en = 0` while `app_rdy = 1` and
   `s_axi_arvalid = 1`.** In `ddr4_v2_2_axi_ar_channel.sv` and `ddr4_v2_2_axi_cmd_fsm.sv`,
   `axready <= ~axvalid_int | cmd_en_last` and `axvalid_int = arready ? arvalid : axvalid`, so `s_axi_arvalid = 1`
   implies `axvalid_int = 1` on every cycle. With no writes in flight (`rnw = 1`), `mc_app_en = axvalid_int &
   r_data_rdy`, proving `r_data_rdy = 0` (`rd_data_fifo_0` and `transaction_fifo_0` pinned at `P_DEPTH = 62`)
   because `c0_ddr4_s_axi_rready` from `axi_smc` was dropping.
3. **`11,115,562` 1-cycle `r_gap` bubbles over `33,554,056` beats is 3.019 beats per gap — 3 beats on, 1 beat
   off (`3 / 4 = 0.750` beats/cycle).** Inspecting the generated `axi_smc` netlist confirmed why: the base shell
   wired `xdma_0/axi_aclk` (**250 MHz**) to `axi_smc/aclk` and `ddr4_0/c0_ddr4_ui_clk` (**333.25 MHz**) to
   `axi_smc/aclk1`. AXI SmartConnect clocks its internal 256-bit switchboard (`swbd_aclk`) on `aclk`:

   ```
   fwe_0 (333.25 MHz S01_AXI) -> async CDC -> 250 MHz switchboard -> async CDC -> ddr4_0 (333.25 MHz M00_AXI)
   ```

   A 256-bit switchboard at 250 MHz has a hard physical ceiling of `250 MHz * 32 B = 8.00 GB/s`
   (`250 / 333.25 = 0.7502` beats per `ui_clk` cycle). Subtracting ~2.5% non-overlapped refresh drain yields
   **7.80 GB/s (0.731 beats/cycle)**, explaining why M3's `P_DEPTH = 30 -> 62` shim patch stopped at 7.80 GB/s.

## 3. Fix: clock `axi_smc`'s switchboard on `c0_ddr4_ui_clk` (333.25 MHz)

In `hw/shell/build_fwe.tcl`, `axi_smc/aclk` and `axi_smc/aclk1` are swapped:

- `axi_smc/aclk` (`swbd_aclk`) <- `ddr4_0/c0_ddr4_ui_clk` (**333.25 MHz**)
- `axi_smc/aclk1` <- `xdma_0/axi_aclk` (**250 MHz**)
- `axi_smc/aresetn` <- `xdma_0/axi_aresetn & rst_ddr4_0_333M/peripheral_aresetn` (via 1-bit `ilvector_logic`
  `and`, so `axi_smc` resets cleanly whenever either PCIe/XDMA or DDR4 resets)

In the generated SmartConnect netlist, `S01_AXI` (`fwe_0`), `M00_AXI` (`ddr4_0`), and `swbd_aclk` now share a
single synchronous 333.25 MHz clock domain (10.66 GB/s switchboard capacity, **zero** async CDCs on the
engine-to-DDR4 path); only `S00_AXI` (`xdma_0`, 250 MHz host DMA) uses an async clock converter.

## 4. Before and after measurements on the KU5P board

### Build timing and utilization

| Build | WNS (ns) | WHS (ns) | Total CLB LUTs | `fwe_0` LUTs | `axi_smc` LUTs / FFs | `ddr4_0` LUTs | RAMB36 / RAMB18 | DSP |
|---|---|---|---|---|---|---|---|---|
| M3 baseline (`migfix=on`) | +0.037 | +0.010 | 105,398 (48.6%) | 65,818 | ~5,237 / 9,219 | ~9,940 | 135 / 6 | 118 |
| M4 counters (250 MHz `axi_smc`) | +0.044 | +0.010 | 106,100 (48.9%) | 66,497 | 5,237 / 9,219 | 9,970 | 135 / 6 | 118 |
| **M4 fix (333.25 MHz `axi_smc` + counters)** | **+0.051** | **+0.010** | **106,061 (48.9%)** | **66,499** | **5,190 / 8,902** | **9,963** | **135 / 6** | **118** |

### H4 1 GiB stream (`116,104 x 17,408` IQ4_XS, `33,554,056` weight beats, resident `load=0`)

| Metric | Before (250 MHz `axi_smc`) | After (333.25 MHz `axi_smc`) | Change |
|---|---|---|---|
| Weight stream bandwidth (`W`) | **7.80 GB/s** | **9.86 GB/s** | **+26.4%** |
| Duty (`beats / ui_clk`, vs 10.66 GB/s peak) | **0.731** (73.1%) | **0.925** (92.5%) | **+19.4 pp** |
| Engine cycles (`CYC_WEIGHT`) | 45,874,989 (137.63 ms) | 36,281,547 (108.85 ms) | -20.9% |
| First-beat read latency (`rd_lat`, resident) | 71–78 cyc | **46 cyc** | **-25 to -32 cyc** |
| `MIG_SHIM_STARVE` (`app_rdy & ~app_en & ~arready`) | 9,405,009 (**20.50%**) | **0 (0.00%)** | **eliminated** |
| `R_GAP_CYC` / `R_GAP_CNT` at `fwe_0/m_axi` | 12.32M cyc (26.86%) / 11.12M gaps (mean 1.11) | 2.73M cyc (7.52%) / 693k gaps (mean 3.93) | -93.8% gap count |
| `MIG_CMD_ACC` (`app_en & app_rdy`) | 33,568,568 (73.17%) | 33,568,568 (**92.52%**) | +19.35 pp |
| `MIG_RDY_LOW` (`!app_rdy`) | 2,827,235 (6.16%) | 2,712,801 (**7.48%**) | physical DRAM floor |
| `MIG_OUTST` (`cmd_acc - rdv`, mean / max) | 14.6 / 27 | **26.0 / 29** | +11.4 beats |
| `MIG_REF_CYC` (`tRFC` refresh + drain) | 2,330,223 (5.08%) | 1,970,502 (**5.43%**) | 13,954 refreshes |
| `MIG_PER_CYC` (periodic DQS tracking) | 161,568 (0.35%) | 102,765 (**0.28%**) | — |
| `MIG_CAS_STALL` (`tCCD_L` / bus turnaround) | 139,953 (0.31%) | 101,445 (**0.28%**) | — |
| `MIG_HOL_STALL` (`STRICT` CAS order wait) | 4,902,601 (10.69%) | 426,132 (**1.17%**) | — |
| `MIG_BG0_CAS` / `MIG_BG1_CAS` | 16,777,028 / 16,777,028 | 16,777,028 / 16,777,028 | exact 50% / 50% |

The remaining **7.48%** `app_rdy_low` (`100.00% - 92.52% = 7.48%`) is the physical DDR4-2666 floor on this
single-rank 32-bit bus: **5.43%** `tRFC` refresh (`467 nCK = 117 ui_clk` + ~24 `ui_clk` group-FSM drain every
`tREFI = 2,600 ui_clk`), **0.28%** periodic DQS gate-tracking reads, and **~1.77%** `PRE` + `ACT` across 32 KiB
8-bank super-page boundaries, post-refresh bank re-activations, and concurrent result writes (`14,513` beats).

### FFN-shaped calls (H4, 20 calls each, `load=1`) and queued expert batches (H5b, median of 20)

- **H4 FFN projections (`load=1`, including activation copy):**
  - `ffn_up` (`K=1`): **9.82 GB/s** (`0.921` beats/cycle, engine median `627.6 us` vs `791.0 us` before)
  - `ffn_up-k2` (`K=2`): **9.77 GB/s** (`0.916` beats/cycle, engine median `631.1 us` vs `791.8 us`)
  - `ffn_up-k4` (`K=4`): **9.67 GB/s** (`0.907` beats/cycle, engine median `638.0 us` vs `793.3 us`)
  - `ffn_down` (`K=1`): **9.84 GB/s** (`0.923` beats/cycle, engine median `628.9 us` vs `795.1 us`)
- **H0–H5 bit-exactness:**
  - `H0` (`id`), `H1` (`refgen`, 32 jobs, up to **10.05 GB/s / 0.942 beats/cycle** on `k5120x4 resident`),
    `H2` (`stress 1000 1`, 77,216 results), `H4` (`bw 1024 20`), `H5a` (`50` random batches, `1,447` jobs,
    `3.61M` results, `2.95 GB` weights): **0 mismatches**.
- **H5b queued expert batches:**

| Batch | Queued before | Queued after | Engine alone after | CSR -> Queued speedup |
|---|---|---|---|---|
| 16 x 512x8, shared activation | 13,501 jobs/s, 7.52 GB/s | **16,753 jobs/s, 9.33 GB/s** | **9.75 GB/s** | 2.06x |
| 64 x 512x8, shared | 13,497 jobs/s, 7.52 GB/s | **16,723 jobs/s, 9.32 GB/s** | **9.76 GB/s** | 2.04x |
| 16 x 512x8, own activations | 13,337 jobs/s, 7.43 GB/s | **16,520 jobs/s, 9.20 GB/s** | **9.71 GB/s** | 2.16x |
| 16 x 1024x8, shared | 6,871 jobs/s, 7.66 GB/s | **8,565 jobs/s, 9.54 GB/s** | **9.76 GB/s** | 1.55x |
| 16 x 2048x8, shared | 3,411 jobs/s, 7.60 GB/s | **4,304 jobs/s, 9.59 GB/s** | **9.76 GB/s** | 1.29x |
| 16 x 2048x16, shared | 1,738 jobs/s, 7.74 GB/s | **2,176 jobs/s, 9.70 GB/s** | **9.82 GB/s** | 1.15x |
| 16 x 768x20, shared | 3,651 jobs/s, 7.63 GB/s | **4,644 jobs/s, 9.70 GB/s** | **9.82 GB/s** | 1.32x |
| 8 x 2048x8, own | 3,426 jobs/s, 7.63 GB/s | **4,268 jobs/s, 9.51 GB/s** | **9.75 GB/s** | 1.32x |
