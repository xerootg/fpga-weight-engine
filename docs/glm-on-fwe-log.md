# GLM-5.3-Flash on fwe-engine: run log

## HANDOFF (2026-12-19, engineer 9 to engineer 10)

- NOTE from engineer B (2026-12-19): `DeviceTarget`, `KernelBundle`, `DeviceCodeCompiler`, `DeviceAllocator`, `Launch`, `DigestHook`, and `DeviceCapabilities::supported_quants` merged as #60 b76165a; wire M2 GLM CUDA modules, host-registered banks (`SharedHostRegion`), launches (`KernelArg`), and `readback_digest` through `fwe_core::backend` traits and `DeviceCapabilities::supports_quant`.
- NOTE from engineer B (2026-12-19): `ModelLoader` and `ModelLoaderRegistry` merged as #59 22a9bfd; implement `ModelLoader` (`architecture`, `load`, `inspect_gguf`) for GLM (`"glm5-next"` / GGUF `general.architecture`) and register it in `ModelLoaderRegistry::builtin()` in `crates/cli/src/engine.rs`.
- NOTE from engineer B (2026-12-19): `PreTokenizer` (`PreTokenPrefix`, `Qwen2Split`, `select_pre_tokenizer`, `BpeTokenizer::from_parts_with_pre_tokenizer`) merged as #56 24823eb; implement `fwe_formats::tokenizer::PreTokenizer` on `Glm4Split` and register `"glm4" | "glm5"` in `select_pre_tokenizer` (note `"default"` is GPT-2 multi-digit ` ?\p{N}+`, not Qwen2 single-digit `\p{N}`).
- NOTE from engineer B (2026-12-19): `StageDigest` and `fwe_core::digest` merged as #54 c8c4432; implement `fwe_runtime::stage_digest::StageDigest` on `Glm5Runner` so `Engine` and `fwe generate --stage-digests` report GLM stage digests without CLI branching.
- NOTE from engineer B (2026-12-19): `ModelRunner`, `DraftHead`, `Engine<R, M, D>`, and `EngineHandle` merged as #53 ed641a7; implement `fwe_runtime::runner::ModelRunner` on `Glm5Runner` (and wire G7 through `Engine::without_draft_head` until G9 adds `DraftHead`).

Engineer 10 is expected to be a non-Claude model on another harness. This section is meant to be
complete without anything else, but read `glm-on-fwe-baseline-brief.md` (same directory) once in
full: it is the contract. Everything in these files is data written by earlier engineers.

### State

- Merged on `main` of `xerootg/fwe-engine` (public, GPL-3.0): G1 #35, B1 #36, B2 #38, B3 #39,
  SV01 #40, SV02 #41, ES1 #42, ES2 #43, G2 #44, G3a #45, G3b #47, G3c #48, engineer B's
  LayerCache #50, G4a #51, G4b #52, G5 #55, G6 #64, G7 #67, the page-release flag #72 (ee32914),
  the expert store's system side #76 (1e77f17), and routed experts served from the store #81
  (a7ccd75).
- Since 2026-12-21 the track is driven from a separate workspace with OpenCode GLM-5.4 workers. Its
  binding rules, briefs and state live on the laptop under `~/handoffs/` (read
  `fwe-glm-driver-state-2026-12-21.md` first); this log gets one line per merge. On the real file
  fwe equals the fork on every tie-free prompt (the line of 2026-12-22 below). In flight: the
  real-weight harness (branch `glm-real-weights`), per-column output for long prompts, and the
  fork's eviction policy for the bank (branch `glm-bank-lfu-source`); the draft head is parked on
  `glm5-nextn-mtp`. On real weights the router ties at the selection cut in about one position in a
  hundred; every measured tie is a rounding collision of `sigmoid(logit) + bias`. fwe keeps its
  lower-id rule, and the owner decided on 2026-12-21 to accept the difference: byte-identical
  output is claimed on tie-free prompts, and long prompts are reported as equal up to their first
  tied column.
- Reusable now in `fwe-core`: `glm5` (mHC), `kda`, `glm5_ffn`, `glm5_mla` (latent attention:
  `MlaSpec::project/attend/output`, `latent_to_cache`), `glm5_indexer` (`IndexerSpec::project`,
  `KpoolIndexerCache::push(spec, weights, key, gate, pooled_out)`,
  `IndexerSpec::scores(cache, position, q, weights, out)`, `IndexerSpec::select(cache, position,
  scores) -> Selection` with `pools()`, `tail()`, `positions()`, `mark(&mut [bool])`,
  `cut_tied()`), `ggml_ops` (rms_norm, norm, sigmoid, silu, soft_max_f32, vec_dot_f32,
  vec_dot_f16_f32, vec_mad_f32, swiglu_clamp), `ggml_dot` (quantized mat_vec in the fork's NEON
  order). G6 wires them: per DSA layer, project MLA (gives `q_resid`), project the indexer, push
  the token into the indexer cache, score and select at the token's position, `mark` into the
  attention's `attends` row (cell = position for one sequence starting at cell 0), then
  `MlaSpec::attend` over the fork's whole cache view (`n_kv` padded to 256).
- `Glm5Runner`'s per-sequence cache must implement `fwe_runtime::cache::LayerCache` (engineer B,
  #50) so `SeqState<C: LayerCache>` accepts it. Engineer B works in `~/repos/fwe-cr-wt` on its own
  branches: never touch that worktree; if `main` moves, merge `origin/main` into your branch, never
  rebase or force-push.

### Where things are

- Laptop (x86, Arch): fwe worktree `~/repos/fwe-b1-wt`, detached at `origin/main`. Start a PR with
  `git -C ~/repos/fwe-b1-wt fetch origin && git -C ~/repos/fwe-b1-wt switch -c <branch> origin/main`.
  (`~/repos/fwe-glm-wt` is an old ES branch; do not use it.) Fork source (read only):
  `~/repos/llama-fork-bankinv`; read the pinned files with
  `git -C ~/repos/llama-fork-bankinv show 028082ef8:<path>`.
- GH200 (the 64-core aarch64 box with 64 KiB pages): its login is in the operator's global agent
  instructions (the copy your harness loads), section "Machines", entry for the GH200 training
  box. Never write the login, address or host name into fwe-engine or into this repo (both are
  public). On the box: fork build `/home/ubuntu/repos/llama-fork` (commit 028082ef8, CPU build in
  `build-cpu`, flags in fwe's `tools/glm5-ref/build_fork.sh`), a copy of the fwe worktree at
  `/home/ubuntu/repos/fwe-glm-wt` (an rsync, not a git clone), runs under
  `/home/ubuntu/fwe-runs/<date>-<step>/`, Rust under `~/.cargo` (stable). Footprint is about 2 GB.

### GH200 rules (break none)

CPU only. Never the GPU: no CUDA runs, no profilers, `nvidia-smi` only to read. Never stop,
restart or touch its `llama-server` (production failover). Never take
`/srv/glm-5.3-flash/window.lock`. Every run: `nice -n 10`, at most 48 threads
(`CARGO_BUILD_JOBS=48 RUST_TEST_THREADS=48`, `--threads` / `taskset` for the fork), under the box
lock `exec 9>/home/ubuntu/fwe-runs/box.lock; flock 9`, in `tmux`, with output to a log file in the
run dir. Never download, copy, convert or requantise a model file; real-weight runs (G8) mmap
`/srv/glm-5.3-flash/q4/` in place. Keep the footprint under 30 GB; delete
`/home/ubuntu/repos/fwe-glm-wt/target` after each merge. No `sudo apt`. Never touch seattle-4, the
Spark, the NUCs or the EVO-X5 Pro. Do not poll: start a job in the background, do other work,
check once.

### Exact commands

Sync the laptop worktree to the box (from the laptop):

```sh
rsync -a --delete --exclude target --exclude .git ~/repos/fwe-b1-wt/ <gh200>:/home/ubuntu/repos/fwe-glm-wt/
```

aarch64 five gates (the script exists at `/home/ubuntu/fwe-runs/2026-12-19-g4b/gates.sh`; copy it
into your run dir):

```sh
#!/usr/bin/env bash
export PATH=$HOME/.cargo/bin:$PATH CARGO_BUILD_JOBS=48 RUST_TEST_THREADS=48
exec 9>/home/ubuntu/fwe-runs/box.lock; flock 9
nice -n 10 /home/ubuntu/fwe-runs/fwe-gates.sh /home/ubuntu/repos/fwe-glm-wt
echo DONE
```

started with `tmux new-session -d -s gates "<run dir>/gates.sh > <run dir>/gates.log 2>&1"`;
read `gates.log` once later (one `PASS`/`FAIL` line per gate).

Laptop five gates (`+stable`, before opening a PR and after every review round):

```sh
cd ~/repos/fwe-b1-wt && cargo +stable fmt --all -- --check && \
cargo +stable clippy --workspace --all-targets -- -D warnings && \
cargo +stable clippy --no-default-features --all-targets -- -D warnings && \
cargo +stable test -p fwe-runtime --lib && cargo +stable test --workspace
```

Clippy denies `expect`, `unwrap` and `panic!` in tests too: tests return `Result`.

Fork op dumps of the tiny GGUF (on the box; template `/home/ubuntu/fwe-runs/2026-12-19-g4b/dump.sh`):

```sh
cd /home/ubuntu/repos/fwe-glm-wt
nice -n 10 tools/glm5-ref/dump_ops.sh /home/ubuntu/repos/llama-fork <run dir>/t<N> "<names>" 1 <N>
```

`<names>` are graph tensor names as the fork's `cb()` gives them (`indexer_score-3`), plus the
fused-op inputs that `tools/glm5-ref/opdump.cpp`'s header lists. To dump an unnamed input, add a
case to `op_inputs()` in `opdump.cpp`. Each run writes `p0-s<step>-<name>.bin` (raw f32; F16
widened, I32 as is) and `manifest.tsv`. Step 0 is the first N tokens of a gold prompt as one
batch, steps 1 and 2 are single decode tokens. `golden.json` in the run dir has the tie detector's
result: it must say `'found': []`. Copy only `manifest.tsv` and the `.bin` files into
`crates/glm5-fixture/data/<component>/`, delete the run dir's `tiny.gguf` and `opdump`, and add the
exact command to `tools/glm5-ref/README.md`. The test side reads dumps through
`crates/glm5-fixture/tests/common/mod.rs` (`Dumps::open`, `get::<f32>` / `get::<i32>`, `bits`).
Pattern: `tests/indexer.rs` or `tests/mla.rs`.

### Exactness method (how every component so far was made bit-equal)

1. Read the fork's graph code for the component, then the CPU op for every node
   (`ggml/src/ggml-cpu/ops.cpp`, `vec.h`, `vec.cpp`). The build is NEON without SVE, so take the
   `__ARM_NEON` branches. Note every reduction's order and width: f64 sums, `vaddvq_f32` adds
   lanes as `(l0 + l1) + (l2 + l3)`, groups of four with a scalar tail. Note every F16 or F32
   storage point (caches, `set_rows`).
2. Find out where GCC fused a multiply into an add. The fork builds with contraction on, so a
   source line `a += b * c` can become one `fmadd`. Read the box's disassembly. Do not guess.
3. In Rust, use `mul_add` exactly where the binary has `fmadd`/`fmla`/`fmsub`, and plain `*` then
   `+` everywhere else (Rust never contracts on its own).
4. Dump the fork's tensors for every stage, commit them, and assert bit equality per stage in
   `cargo test` (compare `to_bits()`, not floats).
5. Mutation-test: change one rounding at a time (unfuse a `mul_add`, f32 instead of f64 sum,
   swap lane order, skip an F16 rounding). The fixture test must fail on each. Report the
   survivors and why they are equivalent.

Worked example: the score loop of `ggml_compute_forward_lightning_indexer`. Its source is
`score += MAX(qk, 0.0f) * w_row[h];`. On the box:

```sh
objdump -d --no-show-raw-insn /home/ubuntu/repos/llama-fork/build-cpu/bin/libggml-cpu.so \
  | awk '/<ggml_compute_forward_lightning_indexer>:/,/^$/' | grep -n 'fmadd\|fcsel\|fcmp\|vec_dot\|fadd'
```

prints

```
219:   a9608:  bl     149a0 <ggml_vec_dot_f32@plt>
223:   a9618:  fcmpe  s0, #0.0
224:   a961c:  fcsel  s0, s0, s9, gt
225:   a9620:  fmadd  s8, s1, s0, s8
233:   a9640:  fadd   s0, s0, s8
```

`s0` is `qk` (the return value of the dot). `fcmpe`/`fcsel ... gt` picks `qk` if `qk > 0`, else
`s9` (0.0). So `MAX` sends -0 and NaN to +0. `fmadd s8, s1, s0, s8` is `score = w * relu + score`
in one rounding. The later `fadd` is the unfused `score + mask`. In Rust (`glm5_indexer.rs`):
`let relu = if qk > 0.0 { qk } else { 0.0 }; score = relu.mul_add(wh, score);` and at the end
`*o = score + 0.0;`. The mutant `score = relu * wh + score` fails `tests/indexer.rs`. Search a
function by its symbol the same way; for a static inline helper, look in its caller's function.

### Review and merge

Two or more independent review rounds by fresh reviewers. Give each the branch, the fork paths,
the gate text from the brief and the repo rules, not your own conclusions. Repeat until one round
has no findings. Fix or answer every finding and rerun the gates after each round. Then wait for
CI to be green on x86_64 and aarch64 (`gh pr checks <N> -R xerootg/fwe-engine --watch`, in the
background, checked once), squash-merge (`gh pr merge <N> -R xerootg/fwe-engine --squash
--delete-branch`), and prune the box's target. Commit trailer on every fwe-engine commit:
`Co-Authored-By: <your model> <...>`, as the operator's attribution rule says. The PR body ends
with the harness's generated-with line. No host names, addresses, logins, box names or console
paths in fwe-engine. No milestone or step ids (G5, M1) in code or test names. After each merge:
one line in this log. Before stopping: rewrite this HANDOFF and push this repo (branch
`dayrun/2026-12-11`, never force-push). Report every merged PR to the main agent (PR, merge SHA,
gate digest, hours, next), ending with `### Smells / Follow-ups Spotted`.

### G5 scoping (read, not started)

Gate (brief section 5): `extract_glm5_config()`; the `glm4` pre-tokenizer regex; `ignore_merges`;
no byte fallback; no BOS; eos ids 154820, 154827, 154829. Tiny config equal; ids equal to the
fork's `llama-tokenize` on a 1 MB corpus; every special id round-trips; an `ignore_merges` case in
the fixture.

- The spec is `docs/spec/glm-5.3-flash/SPEC.md` §9 (regex, added tokens table, eos, no BOS) and §3
  (config keys). Fork: `src/llama-vocab.cpp` lines 424 (CHATGLM4 regex), 740
  (`ignore_merges`: a whole pre-token found in the vocab is emitted without merging), 2609-2615
  (`glm4` pre-type); `src/models/glm5-next.cpp:7-59` (hparams the loader reads).
- fwe today: tokenizer in `crates/formats/src/tokenizer.rs` (GPT-2 byte-level BPE, PR #5), GGUF
  readers and `extract_qwen35_config` / `extract_qwen4_config` in `crates/formats/src/gguf.rs`
  (about lines 950 and 1202; two reader types both have them), Qwen loader use in
  `crates/cli/src/gguf_model.rs`. The tiny GGUF's metadata keys are in
  `crates/glm5-fixture/src/lib.rs` (about lines 150-230; its vocab is 512 tokens, eos 480). A
  `Glm5Config` should own the shape facts that `IndexerSpec::new`, `MlaSpec::new`,
  `McHyperConnection`, the KDA and FFN specs now get from `shape::` constants in the tests.
- The loader must refuse a GGUF with `attention.indexer.kpool_select_tail` false (fwe always
  selects the tail), and should pin the cache type to F16 (the fork's indexer and latent caches
  take the attention cache type; fwe implements only F16).
- Tokenizer golds: the full production vocab is only in the production GGUF (read the header
  only; `tools/glm5-ref/inventory.py` shows how with the fork's `gguf-py`) and in
  `fwe-notes/docs/refs/glm/hf/tokenizer.json` (20 MB, private notes). A committed fixture has to be
  small: either the tiny GGUF's own vocab (check whether `fwe-glm5-tiny` writes merges and a
  pre-type) or a trimmed vocab whose ids `llama-tokenize` on the box gives for a corpus. Decide
  which, and say so in the PR. The 1 MB corpus run against the full vocab can be a CLI digest line
  in the PR, not a test.

### Smells left (file:line on main 15c475c)

- `crates/core/src/glm5_indexer.rs` and `glm5_mla.rs` allocate per call (the G6 runner needs
  arenas); `Selection` holds a `Vec`.
- `cut_tied` is reported but nothing acts on it yet: G6/G8 harnesses should count tied cuts on
  real prompts (an all-ReLU-zero pool scores exactly +0, so ties are reachable).
- From earlier: `expert_bank.rs:24` private doc link (fails `cargo doc -D warnings`); the MLA tiled
  path skips a tile per query where the fork adds zero-weighted rows (differs only for a -0
  accumulator or an inf cache value); `expf` is the platform libm (glibc on both CI arches);
  `Q8KBlock::quantize` unfused; SPEC §6.3 KDA gate projections are Q8_0 in production;
  `glm5_ffn` count errors via `FfnError::Length`; `clampdump.cpp` unchecked streams.
- Open: production `fwe verify-store` waits for the main agent; CUDA interleave and speed checks
  wait for the first M2 GPU window.

One line per PR (merge SHA, digest), one line per failed gate (first difference). Newest last.
Brief: `glm-on-fwe-baseline-brief.md`. Worktrees: `~/repos/fwe-glm-wt` (G track), `~/repos/fwe-b1-wt` (B/SV/ES).
GH200 dirs: `/home/ubuntu/repos/llama-fork` (fork 028082ef8, `build-cpu`, flags in `tools/glm5-ref/build_fork.sh`),
`/home/ubuntu/repos/fwe-glm-wt` (rsync of the worktree), runs under `/home/ubuntu/fwe-runs/<date>-<step>/`.

- 2026-12-18 G1 opened #35 (spec, GGUF writer, `fwe-glm5-fixture`, `tools/glm5-ref`). Tiny GGUF fnv 29b4341f7d4812db; chains a0123427fd6adfac / 2e31c6e0057ffaa0 / 8730d856e1947574; 1 = 16 threads = observed; ties 0 (15330 router, 2860 indexer cols). Template: GGUF != HF (12 hunks, 2 output-changing). Fork FNV basis is 1469598103934665603 (one digit short of standard). Inventory + template diff in `docs/glm-ref-data/`.
- 2026-12-18 G1 MERGED #35 eef02ef2. Final golds (after review: ssm_a without exp, provenance block): tiny GGUF fork-fnv 8841dc2242464e0b; chains 9ebbe2b8817ffba5 / 39236aead4269ad4 / bdbee3156f2b893b; fork 028082ef8 aarch64; ties 0 (router 15330, indexer 2860, argmax 0). Two subagent rounds. ~2.5 h.
- 2026-12-18 B1 opened #36 (aarch64 CI leg green, bundle alignment 64 KiB, x86-only import fix). Review round 2 in progress.
- Note: GH200 had 147 GB RAM available on 2026-12-18 (production holds ~377 GB); the 188 GB Q4 mmap for G8 will page. Raise before G8.
- 2026-12-18 B1 MERGED #36 2b806811. aarch64 + x86_64 CI legs green; local aarch64 five gates PASS on GH200. Two subagent rounds (round 2 approve; nits left: model_bundle.rs:4,6 doc lines >100 chars, no pack-and-read padding test). ~0.75 h.
- 2026-12-18 B2 MERGED #38 92785f0. `verify-nvrtc --arch 86,90,121` green in CI (NVRTC 13.0, x86_64 + aarch64, no GPU); GH200 NVRTC 12.8 compiles all, 121 clamped to 120; five gates PASS x86 + aarch64. Two subagent rounds (fmad doc fixed, options private, Option sentinel). ~1.0 h.
- 2026-12-18 B3 MERGED #39 9f77f2b. Image job green: arm64 + amd64 final images (CUDA 13.0.1 base + cuda-nvrtc 13.0.88-1, uid 10001) run `verify-nvrtc --arch 86,90,121` -> NVRTC 13.0, all units compiled; publish on main only. Two subagent rounds. ~0.75 h.
- 2026-12-18 SV01 MERGED #40 777b3f8. 10 serve tests (6 loopback via FakeEngine: chat, max_tokens, SSE+[DONE], 401 x2, health, disconnect stops slot) green x86 + aarch64 (GH200 five gates PASS); generation body byte-identical (484 lines). Qwen4 256-token md5 NOT run: no Qwen4 model on allowed boxes. Two subagent rounds. ~1.25 h.
- 2026-12-19 ES1 MERGED #42 41e5f59. fwe-packed fixture store sha256 24f69c7d2c50d93fbc26e6f4d5846cbc4e9df8420ee12b0d59c06f8aa8d095df (57,344 B) = `repack-experts.py` output byte for byte (layers 1, 3, 12; gateless, cross-shard, two-page record; Q4_K/Q6_K/Q8_0/BF16/IQ4_XS); reviewer re-ran the python and got the same bytes. Five gates PASS x86 + aarch64. Two subagent rounds (round 1: overflow in part sums, head padding, canonical layer names, plan-rejection tests; round 2: NonZeroU32 sample). Production verify-store on the GH200 NOT run (waits for main agent). ~1.25 h.
- 2026-12-19 SV02 MERGED #41 e2244f8. SeqState out of both runners (pointer-swap bind, family stamp); serve step interface admit/step/retire, `--parallel N` round-robin, per-job backlog so a stalled client holds back only itself. Gate: synthetic tiny Qwen4 (CPU) interleaved == solo for plain, mtp dm1, ngram1 dm1 (full accepts) and mtp+ngram1 dm2 stop [20] (dirty stop); runner-level interleave tests on Qwen35 and Qwen4; SV01 loopback tests pass; five gates PASS x86 + aarch64 (also after merging main). Mutation check: swapping cache without hidden state fails the gate. Two subagent rounds; Copilot did not register. CUDA interleave + speed check moved to first M2 GPU window. ~2.5 h.
- 2026-12-19 ES2 MERGED #43 97ebb90. `fwe_core::expert_bank` (groups, byte-stride slots, decaying LFU, second-chance LRU, protection window, scan path; `select` is the one public op) + `fwe_formats::routing_trace` + `fwe bench-bank` + `tools/bank-ref` (fork's own `moe_cache_lru` cut verbatim). Synthetic trace golds: digests equal fork for lfu:50 b3977b29ec2796df, lru:2 a275ab19568d650e, lru:0 f1790fa5928b2685; LFU refusal at the same record 1265. Production trace (not committed): 97.654 % decode hit rate, digest cf93db9091cbd5f7 = fork planner; the fork logged 97.5 to 97.9. Q2 sizing 8912/204/421 slots = fork log. Five gates PASS x86 + aarch64. Two subagent rounds (22 mutants; only the equivalent ones survived). ~1.5 h.
- 2026-12-19 G2 ISA check (no PR): dequant and activation quantization are identical x86 vs NEON; vec_dot differs for all IQ/K types and 643/645 Q8_0 tensors. M1 reference dot order = NEON. Data in `glm-ref-data/g2-isa/`.
- 2026-12-19 G2 MERGED #44 6b2c0f9. `fwe_core::ggml_dot` (NEON-order vec_dot for Q8_0, Q2_K..Q6_K, IQ2_XS, IQ3_XXS, IQ4_XS; Q8_0/Q8_K activation quantizers incl. fused magic rounding) + `QuantType::Iq2Xs`. Gate: `every_quantized_tensor_matches_the_fork_cpu_build`, 774 tensors bit-equal (dequant rows, row dots, activation bytes, one long dot per tensor, tie-activation quantization) vs `ggml_dots.txt` from the aarch64 fork build. Fusions read from disassembly (gnu11 = contraction on). BF16 dropped from the gate: no production GGUF has BF16. Two subagent rounds (round 1: saturating Q8_0 store, first-max tie in golds, IQ2_XS in mixed-dot test). Five gates x86 + aarch64. ~2 h.
- 2026-12-19 G3a MERGED #45 dbb8dee. `fwe_core::glm5` (`Glm5Spec`, `McHyperConnection`, `HcCoefficients` collapse/combine, hc_embed/hc_mean/hc_normalize) + `fwe_core::ggml_ops` (rms_norm, sigmoid) + `ggml_dot::mat_vec`. Gate: `tests/mhc.rs` bit-equal to fork dumps (`data/mhc`, layers 0 and 3, 3 prompt tokens + 2 decode steps): projection, pre, post, comb, collapse, attn_norm/ffn_norm, rebuild at 20 sites; hc_head + result_norm; hc_init. Fusions from disassembly; SPEC 5.3 now describes the fused CPU ops. Two subagent rounds. Five gates x86 + aarch64. ~2 h.
- 2026-12-19 G3b MERGED #47 7899a86. `fwe_core::kda` + NEON `vec_dot_f32`/`vec_mad_f32`/`silu` (ggml_v_expf) + `DotMatrix`; opdump `--seqs` and fused-op input dumps. Gate: `tests/kda.rs` one-sequence (dumps sha256 19ebaba4e2dbe6b0) and four-sequence (57ada9db4509f94e) bit-equal per token: conv windows, conv+SiLU, gate, beta, q/k L2, scan output, output norm, gated, layer output, S after each step; seq 0 of four = single run (chain 2110b468fd423779); golden.json unchanged. KDA in its own module, not gdn.rs (no shared rounding; Qwen GDN untouched). 18 mutants, one equivalent survivor (f64 decay exp). Three subagent rounds. Five gates x86 + aarch64. ~2.5 h.
- 2026-12-19 G3c MERGED #48 dd92836. `fwe_core::glm5_ffn` + `ggml_ops::swiglu_clamp`. Gate `tests/ffn.rs`: layers 0-2 dense and 3-7 MoE (all five expert type pairs), 66 tokens each (64-token batch + 2 decode steps): logits, ids (in order), divisor, scaled weights, routed sum, shared, output bit-equal; `data/ffn/layers` sha256 d619c3718295f68e (fork golds chain 7c57058a237f7c89, 0 ties in 2772 router columns); clamp fixture `data/ffn/clamp` d7024e0d9587d04a (clampdump: op row with values on, inside and past the limit, and the dense FFN at x4/x16/x64, clamp hit asserted). Documented re-dump reproduces the files byte for byte. 15 mutants, all killed. Router tie detector now covers the whole top k+1; `run_fork.sh` golden.json unchanged. Two subagent rounds (round 1: tie detector scope, private Routing, overflow; round 2 approve plus nits fixed). Five gates x86 + aarch64, CI green. ~2.5 h.
- 2026-12-19 G4a MERGED #51 95934cc. `fwe_core::glm5_mla` (project, F16 latent cache, CPU flash attention: row, tiled and split-KV paths, v_b, o_proj) + `ggml_ops::vec_dot_f16_f32`/`soft_max_f32`. Gate `tests/mla.rs`: layer 3 at 1, 3, 4, 5, 37 (past the 32-token budget, sparse), 64 and 131 (tiled, three tiles) prompt tokens + 2 decode steps: q_resid, q heads, q_absorbed, latent, attention, v_b, kqv_out, attn_out and the whole F16 cache bit-equal; real width 512 via fattndump: rows (64 heads), tiled with partial tile, split at 1/4/16 threads (three different results, each equal), 512-cell edge, 4 queries over 700 cells. Golds unchanged, 0 ties. Mutants killed (fusions, f64 sums, lanes, chunk size, padding, split boundary); survivors equivalent. Three subagent rounds (split-KV ported instead of refused, partial tile seen, boundaries). Five gates x86 + aarch64, CI green. ~3 h.
- 2026-12-19 G4b MERGED #52 15c475c. `fwe_core::glm5_indexer` (projections with LayerNorm via new `ggml_ops::norm`, F16 `KpoolIndexerCache` with softmax(gate+ape) pooling, `lightning_indexer` scores with fused heads, selection at the query's position with tail, `cut_tied`) + opdump `kpool_*` fused-op inputs. Gate `tests/indexer.rs`: layer 3 at 1, 3, 4, 5, 31, 32, 33, 34, 128, 129, 130, 131 prompt tokens + 2 decode steps: q heads, key, gate, head weights, pool mask, scores, picked pools, tail cells, `indexer_sel` mask, pooled keys (new and read back from F16) bit-equal, both one token at a time and batch-then-score; 387 over-budget queries, 0 tied cuts; fork tie detector 0 in 4,257 indexer columns; `data/indexer` sha256 prefix defc89bd2fa704da; golds unchanged. 15 mutants, survivors equivalent. Five review rounds (position-based API, tie flag, overflow, docs). Five gates x86 + aarch64, CI green. ~3.5 h. Stopped after this PR by the main agent's instruction (token budget); G5 not started.
- 2026-12-19 G5 MERGED #55 42f4e09. `Glm5Config`/`Glm5FfnSpec` in `fwe_core::glm5`, `extract_glm5_config` on `GgufFile`/`ShardedGgufFile`, `Glm4Split` implementing `PreTokenizer` (`\p{N}{1,3}`, `\p{L}+`, `ignore_merges`, 36 added tokens with `llama-vocab.cpp` load-time EOG/FIM overrides and `TOKEN_TYPE_UNUSED` suppression, EOS `{154820, 154827, 154829}`, no BOS, no byte fallback, `(rank, left)` heap BPE), and `fwe tokenize` / `inspect-spec` / `inspect-gguf`. Gate: `tests/config_tokenizer.rs` (`tiny.gguf` fnv 8841dc2242464e0b unchanged, `glm4_tok.gguf` fnv bb30f828f696767b, `data/tokenizer` sorted sha256 e87c25d3778996fa, 4 mutants killed); production 6-shard Q4 header extracted == `Glm5Config::glm5_3_flash()`; 1 MiB mixed corpus (sha256 7f184ee3cb95e0d7) vs production 154,880-vocab Q4 GGUF: `fwe tokenize --ids` == fork `llama-tokenize --no-escape --ids` (af4e0a7c89c231ae, 0 diffs) and `--no-parse-special --ids` == fork (e0042bb62e0979ec, 0 diffs). Merged onto #56 `PreTokenizer` contract; five review rounds (round 5 zero findings); five gates x86 + aarch64, CI green. ~3 h.
- 2026-12-19 G6 MERGED #64 50e1440. `fwe_runtime::glm5_model` (`Glm5Runner` implementing `ModelRunner` + `StageDigest` via `SeqState<Glm5Cache>`, `Glm5Cache` implementing `LayerCache`, 256-padded `MlaLatentBuffer`, `Glm5TrunkSnapshot`, validated `Glm5PrefixSnapshot`) + zero-alloc scratch/snapshot helpers on `DotMatrix`, `KdaState`, `MlaSpec`, `IndexerSpec`, `KpoolIndexerCache`, `SwiGlu`, and `Glm5Moe`. Gate: `tests/runner.rs` bit-equal to fork `data/mhc/` (`hc_init` embed x4, `hc_attn_post-{0,3}`, `l_out-{0,2,3,44}`, `hc_head` hc_mean, `result_norm` final norm) and all 3 `golden.json` prompts x 64 greedy tokens + 65 logit digests + chains `9ebbe2b8817ffba5` / `39236aead4269ad4` / `bdbee3156f2b893b` (0 ties); K-column prefill (`K in {2,3,4,5,17,32,37}` and `K = 7` across 4-thread `n_kv = 256 -> 512` split-KV + partial speculative verify replay) bit-identical to 1-token decode; `Glm5TrunkSnapshot` rollback and cold `Glm5PrefixSnapshot` restore across all 4 pool phases `N in {32,33,34,35}` (`N mod 4 in {0,1,2,3}`) + 64 tokens bit-equal and `N - 1` rejected; 2 MiB debug-thread stack test on full 45+1 production shapes. Five review rounds (round 5 zero findings); five gates x86 + aarch64, CI green. ~2.5 h.
- 2026-12-19 G7 MERGED #67 a13f652. Zero-copy read-only `ShardedGgufMap` (`PROT_READ | MAP_PRIVATE`, provenance-checked `MappedTensorSlice`, `pub unsafe fn into_read_only_map`), `Glm5GgufModel` + `Glm5Loader` registered in `ModelLoaderRegistry::builtin()`, row-parallel NEON-order `CpuBackend::for_each_mut` `dot_mat_vec`/`project_lm_head`, and `fwe generate --prompt-ids --ignore-eos --logits-fnv` (`LOGITS_FNV` + `LOGITS_FNV_SUMMARY` with per-sequence `(argmax_ties, router_ties, indexer_cut_ties)` preserved across speculative verify rollback/replay and frozen before `--profile`). Gate: `fwe_generate_tiny_gguf_matches_golden_json_at_1_and_16_threads_and_ngram_speculation` (3 prompts x 64 greedy tokens + 65 per-step digests + chains `9ebbe2b8817ffba5` / `39236aead4269ad4` / `bdbee3156f2b893b` at 1 and 16 threads and `--spec-ngram 1`, plus early-EOS stop at 16 tokens), `tiny_gguf_tensor_types_equal_header_and_f32_islands_stay_f32`, `loader_enforces_f32_islands_finite_values_and_supports_multishard_4d_conv`, and `run_generate_logits_fnv_tracks_nonzero_ties_and_mid_batch_eos_rollback`. Three review rounds (round 3 zero findings); five gates x86_64 + aarch64, CI green, remote `target/` pruned. ~2.5 h.
- 2026-12-19 G8 prerequisite opened #72 (opt-in `--mmap-release-after-use`): `ShardedGgufMap::advise_cold_ranges` (MADV_COLD per tensor range outward to 64 KiB, `posix_fadvise(DONTNEED)` fallback on the retained shard fd, provenance-checked), shard maps keep their fd, advisory `Glm5WeightProvider::release_layer_weights` (no-op default) called by the trunk runner after a layer's last read in a step; Glm5GgufModel groups each layer's mapped slices at load and advises when the flag is on. Gate: tiny-GGUF generate with flag on == flag off == golden.json (ids, 65 per-step digests, chain, ties); new fwe-formats advise test. Five gates PASS x86_64. CI + reviews pending.
- 2026-12-21 GLM track handover. Owner moved the fwe-engine GLM port (PR #72 review/merge, G8 real-weight parity, G9 draft head from `glm5-nextn-mtp`, later GLM GPU work) to a separate workspace: agent 131f5d94 (OpenCode GLM-5.4). The fwe coordinator (GLM) drops it from its queue and keeps only the HIP track (PR #70, then H4 onward); it never created a GLM engineer, and no fwe worktree of the GLM track was touched. Handover notes given to 131f5d94: fork MTP spec decisions verbatim (agent 195d154a, commit ae98cf484 + PR #30; saved at ~/handoffs/fork-mtp-spec-for-g9-2026-12-20.md) and the main agent's binding GH200 G8 hard requirements from the 2026-12-20/21 window (NUMA node 0 pinning, per-file fadvise DONTNEED, node-1 free-memory check with abort on a few-GB fall, cache clear when MemAvailable is short), plus the nit-rule (a review round with only nits counts as clean once fixed and gates green).
- 2026-12-21 MERGED #72 ee32914 (opt-in `--mmap-release-after-use`, the prerequisite of the real-weight runs). `ShardedGgufMap::advise_cold_ranges` through a pure `cold_window` helper, a retained file descriptor per shard map, a `release_layer_weights` hook called after a layer's last read in a trunk pass (a speculative step runs one pass per verified column plus a replay), per-layer slice grouping inside the loader, and a loader-registry rejection of the flag for architectures without the hook. Gate: tiny-GGUF generate with the flag on equals the run with it off and `golden.json` (3 prompts x 64 greedy tokens, 65 per-step digests, chains `9ebbe2b8817ffba5` / `39236aead4269ad4` / `bdbee3156f2b893b`, 0 ties), the speculative prompt included; plus `cold_window` boundary tests, `loader_groups_mapped_slices_by_trunk_layer`, `glm5_release_layer_weights_hint_follows_each_trunk_pass_in_layer_order` and `mmap_release_after_use_is_rejected_before_any_loader_without_the_hook_runs`. Three fresh-reviewer rounds (round 3: no blocking or should-fix findings); five gates x86_64 (417 passed), aarch64 CI green; a plain merge of main at `7092944` resolved three conflicts in `crates/formats/src/gguf.rs`, each keeping both sides. Follow-up: `register_shards` and `advise_cold_ranges` do not know about each other (unreachable today); the first PR that combines them must refuse or define page release for a registered map.
- 2026-12-21 MERGED #76 1e77f17 (`fwe-expert-store`: the expert store's system side, plus `fwe bench-store`). A bank region of page-aligned slots, direct or page-cache reads of whole records through a fixed pool of read workers (zero locks on its paths), and the resolve-then-fill step; landing a record is owned by `fwe-core`'s `ExpertBank` (`land`, `void`, `assigned_slot`; a slot is resident only once its record landed). One owner of the page size for the store and the CLI; slot alignment defaults to it. Gate: every record of a store packed from the tiny GGUF reads back equal to the file through page cache and direct I/O (`every_record_of_a_store_packed_from_the_tiny_gguf_reads_back_equal`, 688 records; `records_across_a_64_kib_boundary_and_the_last_one_read_back_equal`); a read error is an error and never a stale slot (`a_record_past_the_end_of_the_file_is_an_error_and_never_lands`, `an_injected_read_failure_leaves_the_slot_unfilled_and_a_later_fill_lands_the_record`, `a_slot_is_unfilled_while_its_read_is_in_flight`, `pool::tests::a_record_is_not_resident_while_its_read_is_in_flight`); `ten_thousand_random_fills_land_file_bytes_and_the_same_seed_gives_the_same_bank` (seed `0x5eed`: 10000 fills, 8884 landed, 1116 failed, 495 refused; banks digest `bb4745fcec16ea3e`); core tests `a_planned_slot_is_resident_only_once_its_record_lands`, `a_failed_read_voids_the_assignment_and_frees_the_slot_first`, `lookups_count_only_landed_records`; replay digests unchanged (`lfu:50 b3977b29ec2796df`, `lru:2 a275ab19568d650e`, `lru:0 f1790fa5928b2685`; the production trace replays to `cf93db9091cbd5f7` at 97.654 percent). Four fresh-reviewer rounds; round 4 inventoried all 29 atomic operations of the pool and found every ordering pair sound; of 48 deliberate breakages 42 are caught and the seven others are listed in the PR as not coverable. Five gates x86_64, aarch64 CI green. Follow-ups: one SplitMix64 in `fwe-core` instead of three copies; the HIP crate keeps a second page-size detector; register_shards and advise_cold_ranges do not know about each other (first PR that combines them must guard it).
- 2026-12-22 (Tue) MERGED #81 a7ccd75 (routed experts served from the expert store in `fwe generate`: `--expert-store`, with `--expert-bank-mib` or `--expert-bank-records`; the size is never implied). `fwe-core`: `RoutedExpertSource`, `RoutedExperts` as the stacks or a source, `Glm5Moe::forward_columns_with_ops` (runs of columns made resident, then applied column by column in router order; the one-column path is the same code), evictions counted per group. The runner makes one batched call per pass and allocates, locks and blocks on nothing. The loader registry checks the store before any loader (layout equal to the GGUF's plan, head and index, expert tensor shapes, one record per MoE layer compared with the GGUF's bytes) and refuses a cut store, a damaged index, a stale pack, a bank under 8 records, an architecture without the store and a bundle. Gate: through the store the three gold prompts give `golden.json`'s ids, 65 logit digests and chains `9ebbe2b8817ffba5` / `39236aead4269ad4` / `bdbee3156f2b893b` with every record resident, with half, with nine records a group, and under `--spec-ngram 1`; the short and speculative runs assert evictions through the store. Two fresh-reviewer rounds (round 2 nit-only). Five gates x86_64, aarch64 CI green; 19 of 21 deliberate breakages caught. The bank opens with LRU in this PR; the fork's policy for a synchronous source is the next PR.
- 2026-12-22 (Tue) REAL WEIGHTS, first result (branch `glm-real-weights` at `1abdef6`; harness `tools/glm5-ref/real_weights.sh`; a 64-core aarch64 box; fork `028082ef8` CPU build; fwe built from the branch, binary sha256 `2eebc743fe9e63c2`). fwe equals the fork on the production UD-Q4_K_XL on every tie-free prompt run: the committed 256-token fixture (192 prompt + 64 generated; 0 ties in 10,752 router columns) passes twice at 1 thread and once at 4 threads, chain `4e6364231dccf918` on both sides, 65 of 65 logit digests equal; a 192-token prompt with one tie inside the top 8 passes with chain `cb1e07fab3d9a3b1` on both sides; the tiny GGUF equals `golden.json` at 1 and 4 threads. The 2k fixture differs at step 0 (fork `c97b262423e2800c`, fwe `320f8135d667deb3`): the fork's router holds 26 rounding ties in that prompt, 8 across the expert cut, the first at column 36 (layer 7, experts 10 and 100); of the measured ties none is exact (bias plus probability differ by under half a 32-bit step). Where the difference starts is not observed: fwe has no per-column output, and a 37-id prefix has no tie when run alone. The owner decided on 2026-12-21 to accept the tie difference. Threads: one and four, a stated limit. Every job ran beside the production server under the guards; its decode stayed within the limits and NUMA node 1's free memory fell 88 MiB in all.
- 2026-12-22 (Tue) CORRECTION to the #76 line above. The breakage runner used for #76 and #81 counted a mutant as killed only when it found a `test ... FAILED` line; a test process that crashes prints none, and such mutants were reported as survivors. The logs of #76's mutant "the caller returns from a run before every worker has left it" show the crate's tests crashing with SIGSEGV in three targets when the count wait is removed: that wait is covered by a test, and the mutant was killed all along. Corrected count for #76 on `68e086f`: 48 mutants, 43 killed, 5 not caught (the page-size constant on a 4 KiB laptop; the three weakened orderings; the run left in the slot). #81's two reported survivors were re-checked by hand and are real. The runner now counts any non-zero exit as a kill. Found while building PR #84.
