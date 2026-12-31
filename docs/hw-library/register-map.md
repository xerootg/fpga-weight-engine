# XCKU5P engine card: BAR and register map

Written 2026-12-30 from the RTL on `main` (437d680), branch `m2/packed-dsp-core` where marked, and the fwe-engine
Rust sources; line numbers are from those revisions. Source tags as in [README.md](README.md): every row is
`[code: ...]` by construction, with the file and line in its Source or RTL column. Hardware checks that confirm the
map: `fwe_test id` reads ID/PARAMS; the flash verification script asserts ID 0x46574531, PARAMS2 URAM 2048 KiB, Q_PARAMS
depth 512 version 1 and MIG_STATUS 0xA501 on the M6 image [measured: 2026-12-28 and 2026-12-30].

Single source of truth for the host-visible address space of the `FWE1` engine card. Every row names the
file and line it was read from. RTL and Rust constants outrank prose; disagreements are listed in section 8.
Paths are repo-relative to this repository; `fwe-engine:` marks the separate Rust host repository `the sibling fwe-engine repository` (its `crates/backend-fpga/src/` files `xdma.rs`, `job.rs`, `queue.rs`, `ring.rs`, `worker.rs`, `lib.rs`, `format.rs`). Offsets in the CSR tables are relative to
the engine segment at BAR0 + 0x6000; the absolute BAR0 offset is given next to each.

## 1. BAR summary

| Design | BAR | Size | Type | Behind it | Source |
|---|---|---|---|---|---|
| all | BAR0 | 32 KiB | 32-bit memory, AXI4-Lite (`xdma_0/M_AXI_LITE` through `axi_smc_1`) | shell peripherals and the engine CSR segment (section 2) | docs/hw-library/board.md ("BARs by design"); fwe-engine: crates/backend-fpga/src/xdma.rs:32 (`BAR0_MAP_BYTES = 32_768`) |
| all | BAR2 | 64 KiB | XDMA config (H2C/C2H channel registers, driver-owned) | XDMA engine; the host uses `_h2c_0`/`_c2h_0` to reach the 2 GiB DDR4 at AXI 0x0000_0000..0x7FFF_FFFF | docs/hw-library/board.md ("BARs by design"); hw/shell/build_fwe.tcl:90-91 |
| base shell, M1-M4 (main) | BAR4 | none | | | hw/shell/build_fwe.tcl (no bypass enable) |
| M5 DDR4-BAR (branch m2/packed-dsp-core, not on main) | BAR4 | 256 MiB | 64-bit prefetchable, `M_AXI_BYPASS` 256-bit AXI4-MM into `axi_smc/S02_AXI` | lower 256 MiB of card DDR4, AXI 0x0000_0000..0x0FFF_FFFF | hw/shell/p2p_ddr4_bar_build.tcl:4-5,29-34,42-43 |
| M6 URAM-BAR (branch m2/packed-dsp-core, not on main) | BAR4 | 2 MiB | 64-bit prefetchable, `M_AXI_BYPASS` through `axi_smc_byp` into `fwe_uram_0/s_axi_a` | 2.00 MiB UltraRAM (64 x URAM288), port A; the same RAM is port B at AXI 0x8000_0000..0x801F_FFFF for `fwe_0/m_axi` and `xdma_0/M_AXI` | hw/shell/p2p_uram_bar_build.tcl:32,37-42,56-57,67-72; hw/rtl/fwe_uram_wrap.v:3,13,15,66,68 (ADDR_WIDTH 21, DATA_WIDTH 256) |

BAR order and sizes per PG195 v4.2: with 64-bit BARs and the PCIe-to-AXI-Lite Master enabled, Table 4 p.17 assigns
AXI4-Lite Master = BAR0, DMA = BAR2, PCIe-to-DMA Bypass = BAR4 (the IP default would be DMA at BAR0, p.105); the DMA
register space is 16 address bits = 64 KiB (Table 37 p.49: Target[15:12], Channel[11:8], Byte Offset[7:0]); poll mode
writes completed-descriptor counts to host memory (p.29); descriptor bypass is enabled per channel with an 8-deep shared
descriptor FIFO (p.47, p.29) [datasheet: PG195 v4.2].

XDMA DDR4 window: `xdma_0/M_AXI` and `fwe_0/m_axi` both see DDR4 at 0x0000_0000, range 0x8000_0000 (2 GiB)
(hw/shell/build_fwe.tcl:90-91; upstream shell assigns the same for `xdma_0/M_AXI`). Nothing above 2 GiB on main.

## 2. BAR0 segments

| BAR0 offset | Size | Block | Notes | Source |
|---|---|---|---|---|
| 0x0000 | 4 KiB | `axi_quad_spi_0` (QSPI flash) | | upstream fpga_sio `create_project.tcl` assign_bd_address (quad_spi offset 0x0, range 0x1000); docs/m1-hw-integration.md:12; docs/hw-library/board.md:99 |
| 0x1000 | 4 KiB | `system_management_wiz_0` (SYSMON) | | upstream `create_project.tcl` (offset 0x1000, range 0x1000); docs/m1-hw-integration.md:12 |
| 0x2000 | 4 KiB | `axi_gpio_0` (USR_ACCESS, all inputs) | section 6 | upstream `create_project.tcl` (offset 0x2000, range 0x1000, `C_ALL_INPUTS {1}`); host/fwe-test/fwe_test.cpp:48 |
| 0x3000 | 4 KiB | `AXI_DNA_v1_0_0` (device DNA) | | upstream `create_project.tcl` (offset 0x3000, range 0x1000); docs/m1-hw-integration.md:12 |
| 0x4000 | 4 KiB (was 16 KiB) | `axi_gpio_1` (DDR4 reset and status) | upstream maps it 0x4000 range 0x4000 (0x4000..0x7FFF); `build_fwe.tcl` re-assigns it to range 0x1000 so the engine fits at 0x6000. Never write it from the host while the engine runs. Section 6 | hw/shell/build_fwe.tcl:83-86; docs/m1-hw-integration.md:11-15; docs/hw-library/board.md (BAR0 shell map bullet) |
| 0x5000 | 4 KiB | free on main. Branch m2/packed-dsp-core: `fwe_probe_0` (`fwe_p2p_probe`) CSR via `axi_smc_1/M06_AXI` | section 7 | hw/shell/p2p_probe_build.tcl:30,34-35 (branch, not on main); docs/hw-library/board.md (BAR0 shell map bullet) |
| 0x6000 | 8 KiB | `fwe_0/s_axil` engine CSR segment (`fwe_axi_wrap`, ADDR_WIDTH 13) | word index = `addr[12:2]`; `addr[12]` set = completion records | hw/shell/build_fwe.tcl:87-89; hw/rtl/fwe_axi_wrap.v:20-21,41; hw/rtl/fwe_axi_top.sv:1020,1062 |

Engine segment internal layout: 0x000..0x124 registers (sections 3-5), 0x128..0xFFF unmapped (read 0, OKAY),
0x1000..0x1FFF completion records (section 4). Unmapped words read 0 with OKAY; BRESP/RRESP are always OKAY
(hw/rtl/fwe_axi_top.sv:992-993,1155). Write strobes are ignored: every write replaces the whole word
(hw/rtl/fwe_axi_top.sv:1024-1025). The slave holds `awready`/`wready`/`arready` low while in reset
(hw/rtl/fwe_axi_top.sv:990-994).

## 3. Engine CSRs (segment at BAR0 + 0x6000)

Reset values: all job registers 0 except `K` = 1; `ID`, `PARAMS`, `PARAMS2`, `Q_PARAMS` are constants
(hw/rtl/fwe_axi_top.sv:1010-1013). R/W column: RW = write register, read back; RO = read only; WO = write only
(reads 0). Rust column: `reg::` is fwe-engine: crates/backend-fpga/src/xdma.rs, `qreg::` is queue.rs.

| Name | Offset (abs) | R/W | Bits and meaning | RTL (hw/rtl/fwe_axi_top.sv) | Rust (fwe-engine: crates/backend-fpga/src) |
|---|---|---|---|---|---|
| `ID` | 0x000 (0x6000) | RO | 0x4657_4531 ("FWE1") | 107, 1073 | `reg::ID` xdma.rs:56; `ENGINE_ID_FWE1` xdma.rs:21; checked at open xdma.rs:888-893 |
| `PARAMS` | 0x004 (0x6004) | RO | [31:24] NB_MAX = 128, [23:16] log2 FDEPTH = 9, [15:8] LAT = 13, [7:0] R = 4; reads 0x8009_0D04 with defaults | 99-101, 1074; FDEPTH default hw/rtl/fwe_axi_wrap.v:10 | not read by Rust |
| `CTRL` | 0x008 (0x6008) | WO | [0] START (pulse; builds descriptor slot 0 from the job registers), [1] LOAD_ACT (with START: copy the activation into the half `ACT_SEL` first), [2] CLEAR (only while idle: clears DONE, STATUS error bits incl. ERR_STRAY, Q_STATUS/Q_ERRS/record count, both halves' poison, and sets K = 1). START is ignored while BUSY | 1036-1040, 458-467, 1030, 396, 486-493 | `reg::CTRL` xdma.rs:57; `CTRL_START_REUSE_ACT = 1` :85, `CTRL_START_LOAD_ACT = 3` :86, `CTRL_CLEAR = 1 << 2` :89 |
| `STATUS` | 0x00C (0x600C) | RO | [31:16] JOB_SEQ[15:0] of the last completed job, [15:12] 0, [11:8] phase (0 idle, 1 activation copy, 2 weights/dot, 3 draining, 4 descriptor fetch), [7] ERR_STRAY (sticky, CLEAR only), [6] ERR_CFG, [5] ERR_AXI, [4] ERR_INTERNAL, [3] ERR_ALIGN, [2] ERR_SPECIAL, [1] DONE, [0] BUSY | 1075-1076, 859-864 (phase), 149-151, 469, 787-830 | `STATUS_BUSY` :78, `STATUS_DONE` :79, `STATUS_ERR_SHIFT = 2` :80, `STATUS_ERR_MASK = 0x3f` :81, `STATUS_SEQ_SHIFT = 16` :82; `status_is_job_done` :93-97 (DONE && !BUSY && seq match); `QUEUE_ERR_AXI = 1 << 3`, `QUEUE_ERR_STRAY = 1 << 5` queue.rs:68,71 (field values after the shift) |
| `W_BASE` | 0x010 (0x6010) | RW | weight region byte address; CHK3 requires [11:0] = 0 and end <= 0x8000_0000 | 1041, 1077, 568-570 | `reg::W_BASE` :59; checked in job.rs:97-107 (`FPGA_AXI_BEAT_BYTES` alignment only, end <= `DDR4_WEIGHT_REGION_END` 0x7EF0_0000) |
| `W_LEN` | 0x014 (0x6014) | RW | weight bytes; must equal GROUPS * NB * 544 | 1042, 1078, 557, 568 | `reg::W_LEN` :60; job.rs:96 |
| `NB` | 0x018 (0x6018) | RW | [7:0] super-blocks per row, 1..128; a write with [31:8] != 0 stores 0 (fails CHK3) | 1043, 1079, 566 | `reg::NB` :61 |
| `GROUPS` | 0x01C (0x601C) | RW | [15:0] row groups of 4, 1..65535; [31:16] != 0 stores 0 | 1044, 1080, 566 | `reg::GROUPS` :62 |
| `ACT_SEL` | 0x020 (0x6020) | RW | [0] activation half used by the job (and written by LOAD_ACT) | 1045, 1081 | `reg::ACT_SEL` :63 (always written 0, job.rs:230) |
| `ACT_BASE` | 0x024 (0x6024) | RW | activation byte address; with LOAD_ACT: [4:0] = 0, region = act_beats * 32 * K bytes, end <= 0x8000_0000, must not overlap the result region | 1046, 1082, 555, 562, 580-583 | `reg::ACT_BASE` :64 (`DDR4_ACT_SLOT` 0x7FF0_0000, job.rs:231) |
| `ACT_NB` | 0x028 (0x6028) | RW | [7:0] super-blocks to copy per column with LOAD_ACT; must be >= NB and <= 128; without LOAD_ACT the resident half must have h_nb >= NB and h_k >= K | 1047, 1083, 580-585 | `reg::ACT_NB` :65 (written = NB, job.rs:232) |
| `RES_BASE` | 0x02C (0x602C) | RW | result byte address, [11:0] = 0; region = groups*16*K bytes (+16 if groups and K both odd), end <= 0x8000_0000, no overlap with weights (or with the activation copy) | 1048, 1084, 559-561, 571-576 | `reg::RES_BASE` :66 (`DDR4_RES_SLOT` 0x7FF8_0000, job.rs:233) |
| `JOB_SEQ` | 0x030 (0x6030) | RW | host tag; [15:0] echoed in STATUS[31:16] and in the record | 1049, 1085, 490 | `reg::JOB_SEQ` :67 |
| `SCRATCH` | 0x034 (0x6034) | RW | no effect (AXI-Lite timing tests) | 1050, 1086 | none |
| `K` | 0x038 (0x6038) | RW | [2:0] columns per job, 1..K_MAX (4); 0 or > K_MAX stores 0 (fails CHK3); sticky across jobs; CLEAR or reset sets 1 | 1052, 1087, 1030, 103 (`KW` = 3) | `reg::K` :69; written every job, job.rs:235 |
| `PARAMS2` | 0x03C (0x603C) | RO | [7:0] K_MAX = 4, [31:8] 0 on main. Branch m2/packed-dsp-core: [31:16] URAM_KIB (2048 with `URAM_BYTES = 2097152`), [15:8] 0 | 1089; branch: hw/rtl/fwe_axi_top.sv:44,1096-1097 | `reg::PARAMS2` :71; `job_columns_from_params2` job.rs:41-50 (0 means 1 column) |
| `CYC_TOTAL` | 0x040 (0x6040) | RO | ui_clk cycles while BUSY, per batch (cleared at START) | 1090, 875, 894 | `reg::CYC_TOTAL` :72 |
| `CYC_ACT` | 0x044 (0x6044) | RO | cycles in C_ACT/C_ACT_END (activation copy) | 1091, 895 | none |
| `CYC_W` | 0x048 (0x6048) | RO | first weight AR to the last weight beat of the batch | 1092, 899-902, 913 | none |
| `BEATS_W` | 0x04C (0x604C) | RO | weight beats accepted by the dot core | 1093, 962-963 | `reg::BEATS_W` :73; compared with `weight_beats()` xdma.rs:1286-1288 |
| `STALL_DDR` | 0x050 (0x6050) | RO | C_RUN cycles after the first weight beat with the read FIFO empty | 1094, 970-971 | none |
| `STALL_OUT` | 0x054 (0x6054) | RO | C_RUN cycles with data ready but the dot core not ready | 1095, 972 | none |
| `RD_LAT_FIRST` | 0x058 (0x6058) | RO | first weight AR to its first R beat | 1096, 903-906 | none |
| `OUTST_MAX` | 0x05C (0x605C) | RO | [15:0] peak engine read beats in flight | 1097, 975 | none |
| `ROWS_WR` | 0x060 (0x6060) | RO | fp32 results written in the batch (rows * K summed) | 1098, 819 | `reg::ROWS_WR` :74; compared with `result_count()` |
| `CYC_DRAIN` | 0x064 (0x6064) | RO | cycles from the last weight beat fed to batch end | 1099, 974 | none |
| `FREE_LO` | 0x070 (0x6070) | RO | free-running 64-bit ui_clk counter low word; reading latches the high word | 1100-1103, 871-873 | none |
| `FREE_HI` | 0x074 (0x6074) | RO | latched high word | 1104 | none |
| `Q_BASE` | 0x080 (0x6080) | RW | DDR4 address of the descriptor array; [4:0] = 0 | 1053, 1105, 398-400 | `qreg::Q_BASE` queue.rs:41; written `DDR4_QUEUE_STAGE` xdma.rs:979 |
| `Q_COUNT` | 0x084 (0x6084) | RW | jobs, 1..QDEPTH (512); Q_BASE + 32*Q_COUNT <= 0x8000_0000 | 1054, 1106, 398-400 | `qreg::Q_COUNT` :42; xdma.rs:980 |
| `Q_CTRL` | 0x088 (0x6088) | WO | [0] START (fetch and run the queue; ignored while BUSY) | 1055, 396 | `qreg::Q_CTRL` :43; `Q_CTRL_START = 1` :52 |
| `Q_STATUS` | 0x08C (0x608C) | RO | [31:16] records written, [15:4] 0, [3] FETCH_ERR (Q_BASE/Q_COUNT refused or SLVERR/RLAST on the fetch; no job ran), [2] ERR (Q_ERRS != 0), [1] DONE, [0] BUSY | 1107-1109, 501-507, 526-531 | `qreg::Q_STATUS` :44; bits :54-63; poll: `BUSY\|DONE == DONE` queue.rs:593-595 |
| `Q_PARAMS` | 0x090 (0x6090) | RO | [23:16] DESC_VERSION = 1, [15:0] QDEPTH = 512; reads 0x0001_0200 | 1110-1111, 43, 108 | `qreg::Q_PARAMS` :45; `QueueParams::from_register` :119-131 (None if depth 0 or version != 1; depth clamped to 1024) |
| `Q_ERRS` | 0x094 (0x6094) | RO | OR of the batch's record error bits in STATUS positions: [7] STRAY (during the batch), [6] CFG, [5] AXI, [4] INTERNAL, [3] ALIGN, [2] SPECIAL; [1:0] 0 | 1112-1113, 144-146, 794, 827, 838 | `qreg::Q_ERRS` :46; read in `check_queue_batch` :656-658 |
| diagnostics | 0x0A0..0x124 | RO | section 5 | 1114-1154 | none |
| records | 0x1000 + 4i (0x7000 + 4i) | RO | completion record i, i < QDEPTH; words 0x1000 + 4*QDEPTH..0x1FFC read 0 | 997, 1067-1070 | `qreg::RECORDS = 0x1000` :48; `MAX_QUEUE_RECORDS = 1024` :75-76 |

Write-address words with no case (0x000, 0x001, 0x003, 0x00F..0x01F, 0x023..) are ignored (hw/rtl/fwe_axi_top.sv:1057).
Rust refuses any offset that is not a multiple of 4 or is above 0x1FFC (`bar0_word_index`, xdma.rs:164-170).

## 4. Queue block, descriptor and record layout, error bits

Descriptor: one 256-bit beat = 8 little-endian 32-bit words, 32 bytes (hw/rtl/fwe_axi_top.sv:154-158, 538-550;
fwe-engine: queue.rs:284-287, 302-319, `QUEUE_DESC_BYTES = 32` :87). CSR START writes the same layout into slot 0
from the job registers (hw/rtl/fwe_axi_top.sv:488-493).

| Word | Bits | Field | Check at I_CHK3 (fail = ERR_CFG record, no AXI traffic) | RTL line |
|---|---|---|---|---|
| w0 | [31:0] | W_BASE | [11:0] = 0; W_BASE + W_LEN <= 0x8000_0000 | 538, 568-570 |
| w1 | [31:0] | W_LEN | = GROUPS * NB * 544 | 539, 557, 568 |
| w2 | [31:0] | ACT_BASE | with LOAD: [4:0] = 0, end <= 0x8000_0000, no overlap with results | 540, 580-583 |
| w3 | [31:0] | RES_BASE | [11:0] = 0; end <= 0x8000_0000; no overlap with weights | 541, 571-576 |
| w4 | [7:0] | NB | 1..128 | 542, 566 |
| w4 | [15:8] | ACT_NB | LOAD: NB <= ACT_NB <= 128; else resident half h_nb >= NB | 543, 581, 585 |
| w4 | [23:16] | K | 1..K_MAX (4); else resident half h_k >= K | 544, 567, 585 |
| w4 | [24] | ACT_SEL | | 545 |
| w4 | [25] | LOAD_ACT | | 546 |
| w4 | [31:26] | reserved | must be 0 (`i_hi_bad`) | 548, 566 |
| w5 | [15:0] | GROUPS | != 0 | 547, 566 |
| w5 | [31:16] | reserved | must be 0 | 548 |
| w6 | [15:0] | JOB_SEQ | echoed in record and STATUS | 549 |
| w6 | [31:16], w7 | reserved | not checked, host writes 0 | 549; queue.rs:313 |

Completion record word (hw/rtl/fwe_axi_top.sv:167, 790, 817-818; fwe-engine: queue.rs:139-158):

| Bits | Meaning |
|---|---|
| [31:16] | JOB_SEQ[15:0] of the job |
| [15:8] | 0 |
| [7] | 0 (stray is never per job) |
| [6] | ERR_CFG: descriptor refused at I_CHK3 (record written with no AXI traffic) |
| [5] | ERR_AXI: SLVERR/DECERR on an activation or weight R beat, or a BRESP error on the result write; also set on a resident job whose half was poisoned by a failed LOAD (737, 751) |
| [4] | ERR_INTERNAL: RLAST mismatch, read-FIFO overflow (766), or the dot core's internal error |
| [3] | ERR_ALIGN: dot core alignment error |
| [2] | ERR_SPECIAL: dot core special-value/overflow error |
| [1] | DONE (always 1 in a written record) |
| [0] | 0 |

Queue flow: host writes `Q_COUNT` descriptors at `Q_BASE`, then `Q_BASE`, `Q_COUNT`, `Q_CTRL.START`. The engine
fetches them with one read command (512-slot BRAM, 512-61), runs jobs through I/C/W (lines 12-24), writes one
record per job in order, counts in `Q_STATUS[31:16]`, sets `Q_STATUS.DONE`. START clears DONE, the count and
batch errors but not the records (473-478). ERR_STRAY: an R or B beat with nothing outstanding sets
STATUS[7] (sticky until CLEAR, 469) and, while a batch runs, Q_ERRS[7] (838).

Rust sequence (fwe-engine: xdma.rs:964-1003): H2C staging to `DDR4_QUEUE_STAGE`; read STATUS and fail on a
stray (`check_idle_before_batch`); `CTRL = CLEAR`; `Q_BASE`; `Q_COUNT`; `Q_CTRL = 1`; poll `Q_STATUS`; read
`STATUS`; `check_queue_batch` (queue.rs:627-687: FETCH_ERR, records, Q_ERRS, STATUS, then `CYC_TOTAL`,
`ROWS_WR`, `BEATS_W` against the plan); C2H from `DDR4_QUEUE_RES`.

## 5. Diagnostic counters (0x0A0..0x124), per batch, MIG tap window = weight stream (`w_cyc_on`)

`mig_dbg[39:0]` comes from a patched `ddr4_0/dbg_bus` (hw/shell/build_fwe.tcl:79,134-135,149): [0] = 1,
[1] app_en, [2] app_rdy, [3] app_cmd == READ, [4] accepted read, [5] app_rd_data_valid, [6] s_axi_arvalid,
[7] s_axi_arready, [11:8] grAccept & useAdr, [12] |txn_fifo_full, [13] |cas_fifo_full, [14] refReq,
[15] periodic read req, [16] rdCAS, [17] winRead & ~tranSentC, [18] winAct, [19] preIss, [20] win_group_cas[0],
[21] |actReq, [22] |preReq, [23] (\|rdReq) & ~winRead, [27:24] txn_fifo_full[3:0], [31:28] cas_fifo_full[3:0],
[39:32] 0xA5. Counting is gated by `mig_tap_ok` = ([39:32] == 0xA5 && [0]) (hw/rtl/fwe_axi_top.sv:382).

| Offset (abs) | Name | Meaning (count condition) | RTL read / count (hw/rtl/fwe_axi_top.sv) |
|---|---|---|---|
| 0x0A0 / 0x0A4 (0x60A0/0x60A4) | `OUTST_SUM_LO/HI` | 64-bit sum over weight-stream cycles of engine read beats in flight; LO read latches HI | 1115-1119, 914 |
| 0x0A8 (0x60A8) | `AR_STALL` | cycles `m_axi_arvalid && !m_axi_arready` | 1120, 915 |
| 0x0AC (0x60AC) | `CREDIT_STALL` | cycles `fwe_axi_rd` holds a burst for FIFO credit or the 32-entry length queue | 1121, 916 |
| 0x0B0 / 0x0B4 / 0x0B8 | `R_GAP_CYC/CNT/MAX` | cycles without an accepted R beat while reads are in flight (after the first weight beat); number of gaps; longest gap | 1122-1124, 917-926 |
| 0x0BC (0x60BC) | `MIG_STATUS` | [15:8] mig_dbg[39:32] (0xA5), [0] tap ok; 0x0000_A501 when live | 1125, 382 |
| 0x0C0 | `MIG_RDY_LOW` | cycles `!app_rdy` | 1126, 932 |
| 0x0C4 | `MIG_CMD_ACC` | `app_en && app_rdy` | 1127, 933 |
| 0x0C8 | `MIG_APP_STALL` | `app_en && !app_rdy` | 1128, 934 |
| 0x0CC | `MIG_SHIM_STARVE` | `!app_en && app_rdy && !s_axi_arready` | 1129, 935 |
| 0x0D0 | `MIG_SAXI_IDLE` | `!app_en && app_rdy && s_axi_arready && !s_axi_arvalid` | 1130, 936 |
| 0x0D4 / 0x0D8 / 0x0DC | `MIG_RDV_GAP_CYC/CNT/MAX` | cycles without `app_rd_data_valid` while MIG reads are outstanding; gap count; longest gap | 1131-1133, 937-947 |
| 0x0E0 | `MIG_REF_CYC` | cycles `refReq` ([14]) | 1134, 948 |
| 0x0E4 | `MIG_PER_CYC` | cycles periodic-read request ([15]) | 1135, 949 |
| 0x0E8 | `MIG_ACT_CNT` | `winAct` ([18]) | 1136, 950 |
| 0x0EC | `MIG_CAS_STALL` | `winRead & ~tranSentC` ([17]) | 1137, 953 |
| 0x0F0 | `MIG_HOL_STALL` | `(\|rdReq) & ~winRead` ([23]) | 1138, 954 |
| 0x0F4 / 0x0F8 | `MIG_BG0_CAS` / `MIG_BG1_CAS` | `rdCAS` with [20] = 0 / = 1 | 1139-1140, 955-956 |
| 0x0FC / 0x100 | `MIG_TXN_FULL` / `MIG_CAS_FULL` | cycles [12] / [13] | 1141-1142, 957-958 |
| 0x104 / 0x108 / 0x10C / 0x110 | `MIG_FSM0..3_ACC` | cycles [8+g] | 1143-1146, 959-960 |
| 0x114 / 0x118 (0x6114/0x6118) | `MIG_OUTST_SUM_LO/HI` | 64-bit sum of MIG reads in flight (accepted reads minus data-valid beats); LO latches HI | 1147-1151, 908-912, 931 |
| 0x11C | `MIG_OUTST_MAX` | [15:0] peak MIG reads in flight | 1152, 912 |
| 0x120 | `MIG_PRE_ACT_WAIT` | cycles [21] or [22] | 1153, 952 |
| 0x124 | `MIG_PRE_CNT` | `preIss` ([19]) | 1154, 951 |

## 6. GPIO0 and GPIO1 (shell `axi_gpio` v2.0 register layout: 0x0 DATA, 0x4 TRI)

Source for the wiring: upstream fpga_sio `fpga_tests/XCKU5P_SINGLE_QSFP_dma_ddr4/create_project.tcl` (the
checkout `build_fwe.tcl` sources, hw/shell/build_fwe.tcl:30-32), cross-checked with docs/hw-library/board.md (BAR0 shell map bullet)
and docs/m1-hw-integration.md:355. `build_fwe.tcl` does not change either GPIO's wiring, only GPIO1's range.

| GPIO | BAR0 | Config | Bit | Direction | Signal |
|---|---|---|---|---|---|
| GPIO0 `axi_gpio_0` | 0x2000 DATA | `C_ALL_INPUTS {1}` (32-bit) | [31:0] | in | `usr_accesse2_read_0/DATA_OUT` (USR_ACCESS word of the loaded bitstream). Writes have no effect (used as a posted-write sink, host/fwe-test/fwe_test.cpp:410-411) |
| GPIO1 `axi_gpio_1` | 0x4000 DATA, 0x4004 TRI | `C_GPIO_WIDTH {5}`, `C_IS_DUAL {0}`, `C_ALL_OUTPUTS {0}`, `C_TRI_DEFAULT {0xFFFFFFFE}` (reads 0x1E in 5 bits) | [0] | out | `gpio_io_o[0]` -> `ilslice_0` -> OR with `!PCI_PERSTN` -> `ddr4_0/sys_rst`. 1 = DDR4 reset (resets MIG, ui_clk logic and the engine, not the SmartConnects; hw/rtl/fwe_axi_top.sv:29-31). Only safe while STATUS.BUSY = 0 |
| | | | [1] | in | `clk_wiz_locked` (`ilconstant`; `clk_wiz_0` has `USE_LOCKED false`, so a constant, not a live lock) |
| | | | [2] | in | `ddr4_0/dbg_pllGate` |
| | | | [3] | in | `ddr4_0/c0_init_calib_complete` (the "GPIO bit 3" of docs/m1-hw-integration.md:355) |
| | | | [4] | in | `ddr4_0/c0_ddr4_ui_clk_sync_rst` |

`ilconcat_0/In0` is unconnected in the upstream script, so DATA[0] reads back the output register, not an input.

## 7. Branch-only CSR: `fwe_p2p_probe` at BAR0 + 0x5000 (branch m2/packed-dsp-core, not on main)

12-bit address, `aclk` 250 MHz domain (hw/rtl/fwe_p2p_probe.sv:11,15,25). Unmapped words read 0xdead_beef (:147).

| Offset (abs) | Name | R/W | Bits | Source (hw/rtl/fwe_p2p_probe.sv) |
|---|---|---|---|---|
| 0x000 (0x5000) | `SRC_LO` | RW | [31:0] peer PCIe address low -> `h2c_dsc_byp_src_addr[31:0]` | 47, 129 |
| 0x004 (0x5004) | `SRC_HI` | RW | [31:0] address high | 48, 129 |
| 0x008 (0x5008) | `DST_LO` | RW | [31:0] card DDR4 destination low -> `h2c_dsc_byp_dst_addr` | 49, 130 |
| 0x00C (0x500C) | `DST_HI` | RW | [31:0] destination high | 50, 130 |
| 0x010 (0x5010) | `LEN` | RW | [27:0] bytes -> `h2c_dsc_byp_len` | 51, 131 |
| 0x014 (0x5014) | `CTRL` | RW | [0] trigger (write 1 to fire one descriptor, write 0 to re-arm) | 52, 110, 144 |
| 0x018 (0x5018) | `STATUS` | RO | [0] busy, [1] descriptor accepted, [2] ready seen, [31:3] 0 | 53, 134, 145 |
| 0x01C (0x501C) | `A_DBG` | RO | [15:0] descriptor load-pulse count, [31:16] write-request count | 54, 95, 118, 146 |

## 8. Host-side ABI as the Rust backend writes it (fwe-engine: crates/backend-fpga/src)

- DDR4 host map (xdma.rs:34-49, queue.rs:89-99): weights `[0, 0x7EF0_0000)` (`DDR4_WEIGHT_REGION_END`), 4 KiB
  aligned slices (lib.rs:52 `FPGA_DDR4_ALIGNMENT = 4096`); queue staging `0x7EF0_0000` + 4 MiB (`DDR4_QUEUE_STAGE`);
  queue result arena `0x7F30_0000` + 12 MiB (`DDR4_QUEUE_RES`, `DDR4_QUEUE_RES_BYTES = 0xC0_0000`); single-job
  activation slot `0x7FF0_0000`, 512 KiB (`DDR4_ACT_SLOT`, `DDR4_ACT_SLOT_BYTES` = `DDR4_RES_SLOT - DDR4_ACT_SLOT`);
  single-job result slot `0x7FF8_0000`, `RES_SLOT_BYTES = 0x40000` (256 KiB = 65,536 f32).
- Single job (`program_job`, job.rs:218-247): writes `W_BASE`, `W_LEN`, `NB`, `GROUPS`, `ACT_SEL = 0`,
  `ACT_BASE = 0x7FF0_0000`, `ACT_NB = NB`, `RES_BASE = 0x7FF8_0000` through a shadow (skips unchanged values,
  `SHADOW_REGS = 0x40/4`, job.rs:188), then `K`, `JOB_SEQ`, `CTRL` (1 or 3) unconditionally. Poll
  `status_is_job_done` (xdma.rs:1257-1273), then read `CYC_TOTAL`, `ROWS_WR`, `BEATS_W`; fault if error bits,
  `ROWS_WR != rows*K` or `BEATS_W != W_LEN/32` (xdma.rs:1280-1300). Result readback: `result_count()*4` rounded up
  to 32-byte beats (job.rs:171-173, `FPGA_AXI_BEAT_BYTES = 32` format.rs:20) from `DDR4_RES_SLOT`.
- `EngineJob::new` (job.rs:84-140) mirrors CHK3: `W_LEN == burst_weight_byte_len(nb, rows)`, 32-byte aligned
  `W_BASE`, end <= `DDR4_WEIGHT_REGION_END`, `1 <= columns <= min(job_columns, FPGA_MAX_JOB_COLUMNS)`, results fit
  the slot. `KCOLUMN_ENGINE_K_MAX = 4` (job.rs:30).
- Queue batch (`QueuePlan::build`, queue.rs:393-521): staging = `count * 32` descriptor bytes, then each activation
  set at a 32-byte-aligned offset; descriptors `act_base = DDR4_QUEUE_STAGE + offset`, `res_base = DDR4_QUEUE_RES +
  res_offset` with each job's result region rounded to `RES_ALIGN = 4096` (queue.rs:105, 472-474); halves assigned
  resident-reuse-first; sequences `seq_base + i` (16-bit wrap). Batch readback: one C2H of `res_len` from
  `DDR4_QUEUE_RES`, scattered per job (queue.rs:525-556). Host readback stride for multi-job single-path batches is
  also page aligned (`READBACK_JOB_ALIGN = 4096`, job.rs:252).
- `ring.rs` `DescriptorSlot` (48 bytes, align 8: sequence u64, weight_ddr_addr u64, activation_host_addr u64,
  result_host_addr u64, row_count u32, super_blocks_per_row u32, column_count u16, format_code u16, flags u32) and
  `CompletionSlot` (16 bytes: sequence u64, status u32, cycles u32) are the host worker-thread ring (ring.rs:14-41,
  worker.rs:40-53 flags 0 compute, 1 upload, 2 queue; status 0 ok, 1 err). Nothing on the card reads them.

## 9. Known disagreements between prose, RTL and host code (both values kept)

1. docs/hw-library/axi-shell.md (before 2026-12-30) said the implemented registers "occupy only 0x000 (ID) to 0x074 (FREE_HI)".
   RTL: registers to 0x124 (hw/rtl/fwe_axi_top.sv:1154) and records at 0x1000..0x17FC (QDEPTH 512). axi-shell.md was
   corrected on 2026-12-30 to point here; the old sentence was the M1 set as `fwe_test.cpp` read it.
2. docs/m1-hw-integration.md:179 lists STATUS phase values 0..3. RTL has phase 4 = descriptor fetch (C_FETCH,
   hw/rtl/fwe_axi_top.sv:862). docs/m3 does not add it either.
3. docs/m1-hw-integration.md:11-13 and the upstream shell map GPIO1 as 16 KiB (0x4000..0x7FFF); the built design is
   4 KiB (hw/shell/build_fwe.tcl:85-86). docs/hw-library/board.md (BAR0 shell map bullet) has the built value.
4. Host DDR4 convention differs between hosts: docs/m1-hw-integration.md:165-167 and host/fwe-test/fwe_test.cpp:76-83
   use weights to 0x7FEF_FFFF and two 256 KiB activation slots (0x7FF0_0000, 0x7FF4_0000); Rust uses weights to
   0x7EF0_0000, a 16 MiB queue arena above it, and one 512 KiB activation slot at 0x7FF0_0000 (xdma.rs:37-43,
   queue.rs:90-96). Both are host conventions; the engine checks only the 2 GiB bound and overlaps.
5. docs/KNOWLEDGE-INDEX.md gap B5 (as written 2026-12-30, before this change) called 0x501C a "write-beat counter". RTL: [31:16] is the write-request count,
   [15:0] the descriptor load-pulse count (hw/rtl/fwe_p2p_probe.sv:54,95,118).
6. Q_PARAMS depth: RTL QDEPTH = 512 and records above 512 read 0 (hw/rtl/fwe_axi_top.sv:1069); Rust accepts and
   clamps a reported depth up to 1024 (queue.rs:75-76,124-126). Not a conflict on today's bitstream; a 1024-deep
   build would need `QDEPTH` <= 1024 (hw/rtl/fwe_axi_top.sv:113) and the branch check is in place.
7. docs/m3-pipelined-engine.md:95 says CLEAR written together with START (0x5) is ignored "while a batch runs". RTL
   while idle: `ctrl_clear && !busy` executes (K = 1, poison cleared, hw/rtl/fwe_axi_top.sv:458-467,1030) and then
   START runs with K = 1 in the same cycle; the doc does not describe the idle case. Flagged, not resolved here.
8. GPIO1 bit 1 is a constant (`clk_wiz_locked` ilconstant, `USE_LOCKED false`), not a live clock-lock indicator;
   no project doc states this. From the upstream `create_project.tcl` only; not verified on hardware.
9. Rust `reg` has no entry for `PARAMS` (0x004) or `SCRATCH`; `fwe-serve-launch` probes ID and PARAMS2 only
   (host/scripts/systemd/fwe-serve-launch:36), so a pre-M3 bitstream fails later with `QueueUnsupported`
   (docs/KNOWLEDGE-INDEX.md:127). Informational.
