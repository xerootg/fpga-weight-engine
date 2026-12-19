# GLM-5.3-Flash on fwe-engine: run log

## HANDOFF (2026-12-18, engineer 2 stopped for context)

- Merged: #35 G1 eef02ef2, #36 B1 2b806811, #38 B2 92785f0, #39 B3 9f77f2b, #40 SV01 777b3f8. No PR in flight.
- Image: `ghcr.io/xerootg/fwe-engine:g9f77f2b` (+`-amd64`/`-arm64`, `:latest`) published by the image workflow on main. The GHCR package is private by default; making it public is an owner setting.
- Next PR: **SV02** (`crates/runtime/src/seq_state.rs`, `--parallel N` interleaved; Copilot review). Its gate as written cannot run on allowed machines: no Qwen4 model on the laptop or GH200, CUDA is off limits on the GH200, and the 17.8 tok/s baseline was seattle-4. Question sent to main agent. Proposed substitute: a `cargo test` on a synthetic tiny Qwen4 (CPU) where two interleaved conversations each equal their solo token stream, plus the FakeEngine loopback tests. SV01 review noted `SlotEngine::generate` is whole-request; SV02 replaces it with a step-level interface (admit/step/retire over `SeqState`).
- If SV02 waits: ES1 (`crates/formats/src/expert_store.rs` K3XS v1, pack/inspect/verify-store; gate sha256-equal to k3s `tools/repack-experts.py` on a fixture), then ES2, then M1 G2..G9.
- Worktrees: `~/repos/fwe-b1-wt`, `~/repos/fwe-glm-wt` (both on merged branches; `git fetch && git switch -c <new> origin/main`). Each rsyncs to `/home/ubuntu/repos/<same>` on the GH200 (`rsync -a --delete --exclude target --exclude .git`); gates via `/home/ubuntu/fwe-runs/fwe-gates.sh <dir>` under tmux + `flock /home/ubuntu/fwe-runs/box.lock` + `nice -n 10`. Targets pruned; footprint ~0.9 GB.
- GH200 NVRTC is 12.8 (no 121: `verify-nvrtc` clamps 121 to 120); CI/image NVRTC 13.0 lists 75..121.
- Smells left: `crates/backend-cuda/src/raii.rs` `cuModuleLoadData failed` drops the CUresult (newer NVRTC + older driver shows as a bare error); `NvrtcApi::load()` dlopens per compile; ci.yml `verify-nvrtc` job duplicates the image gate; plus engineer 1's list (gguf_model.rs second GGUF writer, model_bundle.rs:4,6 long doc lines, no pack-and-read padding test).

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
