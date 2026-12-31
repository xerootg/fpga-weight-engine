# Measurements ledger: every archived bitstream and what it measured

Written 2026-12-30. One row per bitstream tag in the box archive (`fpga-build/archive/<tag>/` in the build user's
home), plus the M1 sub-builds that were never archived under a tag. Source tags as in [README.md](README.md).

**Verification status.** "Tool-verified 2026-12-30" means the value was read by a script from the box artifact that
day (sha256 of the file, `timing.rpt` summary row, `util.rpt` rows, build-log `BUILDNOTE` lines, `lspci`, sysfs).
"Agent-reported" means the value was written into a milestone document or a handoff by the agent that ran the test
and the raw log was not re-read on 2026-12-30; the log name is given where known. Neither the bitstreams nor the
reports are in git (KNOWLEDGE-INDEX gap D4).

## 1. Archive ledger

All archived builds have WHS +0.010 ns and TNS 0 [tool-verified 2026-12-30]. Part xcku5p-ffvb676-2-i in every log.

| Tag (archive directory) | Built | Repo commit | `.bit` sha256 | WNS (ns) | LUT | FF | BRAM tiles | URAM | DSP | Notes |
|---|---|---|---|---|---|---|---|---|---|---|
| M1 `13b046d` (sub-build, not tagged) | 2026-12-09 | 13b046d | not archived | +0.117 | 58,851 (27%) | | 94 (20%) | 0 | 34 (2%) | first full build, 2 jobs; util from m1-hw-integration.md §11 (agent-reported); WNS tool-verified from the build log |
| M1 `burst64-3e068db` (sub-build) | 2026-12-09/10 | 3e068db | not archived | +0.191 | 58,851 | | | 0 | 34 | the M1 measurement bitstream; `fwe_0` 19,144 LUTs, 14,648 FFs (agent-reported); WNS tool-verified |
| M1 `adbea34` (sub-build) | 2026-12-09 | adbea34 | not archived | +0.056 | | | | | | WNS tool-verified from the build log |
| M1 `burst128-1ec5e62` (`fwe-b128`) | 2026-12-10 | 1ec5e62 (`diag/ddr-burst`) | not archived | +0.128 | | | | | | agent-reported (mig-ddr4.md dead end) |
| `m2-2026-12-16-wns0.018` | 2026-12-16 | unknown (M2 K-column) | `e30714f7448d88e7391ac383dadae4c874620c380a26917fa07a756e93aada93` | +0.018 | no util.rpt archived | | | | | 251,353 setup endpoints; `build.log` archived |
| `m3-wns0.054` | 2026-12-18 | M3 (merged as acb4896, PR #15) | `1efba0e5f46359595c45696fb11808dd69da4994f8dfdeb3ffec57ee080243c6` | +0.054 | 105,398 (48.58%) | 98,371 (22.67%) | 138 (28.75%) | 0 | 118 (6.47%) | first Strict + shim-62 build |
| `migonly-wns0.009` | 2026-12-18 | M2 engine + M3 MIG fix only | `a2bea09371a9753e2a743bcdd1fce3838233e7f2157230a433663fb80668c1a7` | +0.009 | no util.rpt archived | | | | | isolates the MIG fix from the pipelined engine |
| `m3fix-wns0.037` | 2026-12-18 | 9c18bda | `bf4dba38a50b34886fc95048be3b753316615b216d32152c48de1844b08675e3` | +0.037 | 105,320 (48.54%) | 97,569 (22.49%) | 138 | 0 | 118 | M3 review fix (stray reporting, poisoned halves); the sha256 prefix in KNOWLEDGE-INDEX D4 matches |
| `m4-counters-wns0.044` | 2026-12-19 | M4 counters only (250 MHz switchboard) | `b175fcb07bdf800006002f714652eb47843caa06dedca23dfd412e80429a23c7` | +0.044 | 106,100 (48.90%) | 97,534 (22.48%) | 138 | 0 | 118 | diagnostics at 0x0A0–0x124, switchboard still 250 MHz |
| `m4-fix-wns0.051` | 2026-12-19 | M4 (merged as 0ff2551, PR #17) | `51b199d23495cb439b7498de750799f5947c15f6ef0229838bf34e0a032e913a` | +0.051 | 106,061 (48.89%) | 97,919 (22.57%) | 138 | 0 | 118 | the production engine until 2026-12-28; `fwe_0` 66,499 LUTs; 271,411 setup endpoints; 8 GTYE4_CHANNEL, 2 GTYE4_COMMON, 1 PCIE40E4 |
| `m5-ddr4-bar-wns0.045` | 2026-12-27 | branch `m2/packed-dsp-core` (M5 doc updated at 27fe6b4; bitstream commit not recorded) | `68547b14773f645af4462f76d007bf16976a9731b367942601eed79a054d14a1` | +0.045 | 108,288 (49.91%) | 100,691 (23.20%) | 138 | 0 | 118 | 256 MiB BAR4 into DDR4; `m5-ddr4-bar-bench.log` archived with it |
| `m6-uram-bar` | 2026-12-28 | branch `m2/packed-dsp-core` e154794 | `.bit` `e2034e79acf8c9a77eb78c0f382d7edef2d16968e5bc3d76141dd594669df350`; `.mcs` `7a504d51547ef53579c0722eb10195e5e8293aa2ae034e1c178300d886683ea8` (34,635,916 bytes); `.prm` `e77dfe47c0ab9fd90c76f0375c202b8e82518ecac7f269b6c830a18e3bf99255` | +0.032 | 110,305 (50.84%) | 111,308 (25.65%) | 154 (32.08%) | **64 (100%)** | 118 | **in the QSPI flash and the JTAG boot image**; 318,950 setup endpoints |
| `factory-mt25qu128-backup.bin` | read back 2026-12-28 | n/a | `57294ea52ce1911c3e32a3bdc47ba84781bd7e8aba017db2d82df28c9b363f01`, 16,777,216 bytes | | | | | | | the factory QSPI image; `.sha256` sidecar, mode 444 |

All sha256, WNS, endpoint and utilization values in this table are tool-verified 2026-12-30 from the archive files
unless the Notes column says agent-reported. The archive holds no `util.rpt` for m2 and migonly; the M1 sub-builds
were never copied into the archive (their build directories still exist under `fpga-build/fwe/`).

## 2. Key measured numbers per bitstream

| Bitstream | Measurement | Value | Source doc / log | Status |
|---|---|---|---|---|
| M1 `burst64-3e068db` | H4 1 GiB stream (116,104 rows × K 17,408) | **7.66 GB/s, 0.719 beats/cycle**, `stall_ddr` 13,136,773, `OUTST_MAX` 512, first-beat latency 70–78 cycles, 0 mismatches | `docs/data/hw-h4-2026-12-09.log` (in git); m1-hw-integration.md §11 | tool-verified (the log is in this repo and was re-read 2026-12-30) |
| M1 `burst64-3e068db` | H4 27B-sized calls (ffn_up 2264×5120, ffn_down 668×17408), 20 each | engine about 810 µs, call median 923.5 / 925.9 µs, **host overhead about 117 µs** | m1-hw-integration.md §11 | agent-reported |
| M1 `burst128-1ec5e62` | H4 1 GiB stream | 7.66 GB/s, 0.719, `stall_ddr` 13,138,094 (within 0.01% of burst64) | mig-ddr4.md dead end; `burst128-1ec5e62.log` on the box | agent-reported |
| M1 step 5 (llama.cpp hook) | system decode | +1.2 to +1.9% | KNOWLEDGE-INDEX §6; `docs/data/m1-step5/` | agent-reported |
| M2 K-column | per-call fixed cost | 37 to 55 µs per call (m2-kcolumn.md says the host split is run-to-run noise and needs more calls) | m2-kcolumn.md | agent-reported |
| m3 / m3fix | H4 1 GiB stream | **7.80 GB/s, 0.731 beats/cycle** (migonly: the same 7.80 with the M2 engine) | m3-pipelined-engine.md §4; `m3-h.log`, `migonly-h.log` on the box | agent-reported |
| m3 | H5b queued batches | 13,501 jobs/s, 7.52 GB/s (16 × 512×8 shared); 1.08–1.38× over one-at-a-time | m3-pipelined-engine.md §4 | agent-reported |
| m3 | H5a | 200 random batches, 6,408 jobs, 12.9 GB, 0 mismatches | m3-pipelined-engine.md §4 | agent-reported |
| `m4-counters` | H4 1 GiB stream with counters | 7.80 GB/s; **controller ready 93.84%** (`MIG_RDY_LOW` 6.16%), `MIG_SHIM_STARVE` 20.50%, `R_GAP_CNT` 11,115,562 (mean 1.11 cycles), engine `OUTST` mean 476.9 max 512 | m4-mig-efficiency.md §2 | agent-reported |
| `m4-fix` | H4 1 GiB stream | **9.86 GB/s, 0.925 beats/cycle (92.5%)**, first-beat latency 46 cycles, `MIG_SHIM_STARVE` 0, `MIG_CMD_ACC` 92.52%, `MIG_RDY_LOW` 7.48% (refresh 5.43%, periodic 0.28%, PRE/ACT about 1.77%) | m4-mig-efficiency.md §4 | agent-reported |
| `m4-fix` | H4 FFN shapes, `load=1` | ffn_up 9.82, ffn_up-k2 9.77, ffn_up-k4 9.67, ffn_down 9.84 GB/s | m4-mig-efficiency.md §4 | agent-reported |
| `m4-fix` | H5b queued batches | 16,753 jobs/s, 9.33 GB/s (16 × 512×8 shared); engine alone 9.75–9.82 GB/s | m4-mig-efficiency.md §4 | agent-reported |
| `m4-fix` | H1 refgen peak | 10.05 GB/s, 0.942 beats/cycle on `k5120x4 resident` | m4-mig-efficiency.md §4 | agent-reported |
| `m5-ddr4-bar` | engine alone (M5 image) | **9.83 GB/s** | branch `m5-nvme-weight-store-feasibility.md`; `m5-ddr4-bar-bench.log` in the archive | agent-reported |
| `m5-ddr4-bar` | engine with a concurrent NVMe P2P fill into BAR4 | engine **6.85 GB/s** + NVMe **2.69 GB/s** = 9.54 GB/s on the DDR4 bus | same | agent-reported |
| `m5-ddr4-bar` | XDMA H2C alone at Gen3 x8 | **5.10 GB/s at 128 KiB, 5.77 GB/s at 2 MiB** transfers; C2H not measured since the move | same; board.md | agent-reported |
| `m5-ddr4-bar` | P2P on the CPU root ports, ACS off | NVMe→FPGA BAR write **PASS**, FPGA→NVMe BAR write **PASS**, FPGA→NVMe read **UR**; zero AER errors | same; KNOWLEDGE-INDEX F2 | agent-reported |
| `m6-uram-bar` | engine exact stream | **9.52 GB/s exact** (bit-exact; the URAM design costs about 0.3 GB/s against m4-fix, cause not analysed) | KNOWLEDGE-INDEX D4 (from the 2026-12-28 session) | agent-reported |
| `m6-uram-bar` | BAR4 ↔ port B cross-port test | 2.00 MiB random pattern written through BAR4 (port A), read back by C2H at 0x8000_0000 (port B): **exact match** | `verify_and_flash_m6.sh` phase 1c assertions | agent-reported (script asserts; `m6_uram_p2p_verify.json` on the box not read) |
| `m6-uram-bar` | NVMe → BAR4 URAM P2P | 16 MiB in 8 × 2 MiB windows, sha256 equal to the kernel `pread` reference; QD1 latency at 4 KiB and 128 KiB and 1 GiB sequential at QD 1/4/16 recorded in the JSON | same | agent-reported; numbers not in any doc |
| `m6-uram-bar` | boot from flash | `boot_hw_device` returned 1; MIG calibrated; Gen3 x8; BAR4 2 MiB; ID/PARAMS2/Q_PARAMS/MIG_STATUS as expected | `verify_and_flash_m6.sh` phase 2b/2c; `lspci`, journal 2026-12-30 | tool-verified 2026-12-30 for lspci (Regions 0/2/4, `8GT/s x8`) and the MIG print in the journal; the rest agent-reported |
| Host XDMA at Gen3 x4 (M1 era) | 64 MiB `dd` | H2C about 3.4 GB/s, C2H about 2.2 GB/s; char-device path with page pinning 2.0–2.3 / 2.6–2.7 GB/s | KNOWLEDGE-INDEX §6 | agent-reported |

## 3. Fixed cost per call: four different measurements

These are often quoted as one number; they are not the same quantity (KNOWLEDGE-INDEX §6). None has been re-measured
since the slot move.

| Value | Bitstream | Method | Source | Status |
|---|---|---|---|---|
| about 117 µs | M1 | `fwe_test` H4 27B-sized calls: call median minus engine time | m1-hw-integration.md §11 | agent-reported |
| 37 to 55 µs | M2 K-column | fwe-engine call bench; the doc itself calls the host split run-to-run noise | m2-kcolumn.md | agent-reported |
| about 110 µs per descriptor batch | M3 | branch `fpga-find-the-win-2026-12-18.md`; derivation not recorded (m3's 13.5k jobs/s is streaming throughput, not fixed cost) | branch doc | agent-reported |
| 30 to 60 µs | M3+, Rust path, idle CPU | `fwe bench-fpga-calls`; the real problem found was a 750 µs stall when xdma poll threads shared cores with workers (fixed by `poll_cpus`) | fwe-engine PR #30; docs/xdma-poll-cpus.md | agent-reported |

## 4. System-level results (with the RTX 3050 still in the box)

| Config | Result | Source | Status |
|---|---|---|---|
| Qwen3.8 on fwe-engine, FPGA share 0.05 | **+2.4%** tokens/s (6.19 vs 6.04) | docs/xdma-poll-cpus.md §measurements | agent-reported |
| share 0.10 | **+3.7%** (6.27) | same | agent-reported |
| share 0.15 | **-12.3%** (5.30) | same | agent-reported |
| fwe-serve A/B through HTTP, share 0.10 vs GPU-only | 5.72 vs 5.48 tok/s, about +4%, identical text | `host/scripts/systemd/README.md` | agent-reported |
| Qwen4 experts (GPU config), share 0.06 | +0.4% to about +1%, within noise; CPU-only at 0.06 is a loss; 0.15 and above lose in every config | fwe-engine `bench/results.md` | agent-reported |
