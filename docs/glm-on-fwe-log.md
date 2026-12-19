# GLM-5.3-Flash on fwe-engine: run log

## HANDOFF (updated after each merge; engineer 2)

- Merged: #35 G1 eef02ef2, #36 B1 2b806811, #38 B2 92785f0, #39 B3 9f77f2b.
- In flight: **SV01** PR #40 branch `serve-split` in `~/repos/fwe-glm-wt` (server.rs -> serve/, SlotEngine, FakeEngine, loopback tests). Round 1 fixed; round 2 running.
- GHCR package `fwe-engine` is private by default: making it public is an owner setting (https://github.com/users/xerootg/packages/container/fwe-engine/settings).
- Then M0: SV02 (Copilot; gate needs a Qwen4 model + CUDA + 17.8 tok/s baseline, none reachable: ask main agent), ES1, ES2. Then M1 G2..G9 (G2 adds IQ2_XS + x86 vs NEON ISA check).
- Worktrees: `~/repos/fwe-b1-wt` and `~/repos/fwe-glm-wt` (both rsync to `/home/ubuntu/repos/<same>` on the GH200; gate script `/home/ubuntu/fwe-runs/fwe-gates.sh <dir>`, run under tmux + flock + nice).
- GH200 NVRTC is 12.8 (no 121: clamps to 120); CI image NVRTC 13.0 lists 75..121.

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
