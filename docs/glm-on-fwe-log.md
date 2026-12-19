# GLM-5.3-Flash on fwe-engine: run log

One line per PR (merge SHA, digest), one line per failed gate (first difference). Newest last.
Brief: `glm-on-fwe-baseline-brief.md`. Worktrees: `~/repos/fwe-glm-wt` (G track), `~/repos/fwe-b1-wt` (B/SV/ES).
GH200 dirs: `/home/ubuntu/repos/llama-fork` (fork 028082ef8, `build-cpu`, flags in `tools/glm5-ref/build_fork.sh`),
`/home/ubuntu/repos/fwe-glm-wt` (rsync of the worktree), runs under `/home/ubuntu/fwe-runs/<date>-<step>/`.

- 2026-12-18 G1 opened #35 (spec, GGUF writer, `fwe-glm5-fixture`, `tools/glm5-ref`). Tiny GGUF fnv 29b4341f7d4812db; chains a0123427fd6adfac / 2e31c6e0057ffaa0 / 8730d856e1947574; 1 = 16 threads = observed; ties 0 (15330 router, 2860 indexer cols). Template: GGUF != HF (12 hunks, 2 output-changing). Fork FNV basis is 1469598103934665603 (one digit short of standard). Inventory + template diff in `docs/glm-ref-data/`.
- 2026-12-18 G1 MERGED #35 eef02ef2. Final golds (after review: ssm_a without exp, provenance block): tiny GGUF fork-fnv 8841dc2242464e0b; chains 9ebbe2b8817ffba5 / 39236aead4269ad4 / bdbee3156f2b893b; fork 028082ef8 aarch64; ties 0 (router 15330, indexer 2860, argmax 0). Two subagent rounds. ~2.5 h.
- 2026-12-18 B1 opened #36 (aarch64 CI leg green, bundle alignment 64 KiB, x86-only import fix). Review round 2 in progress.
- Note: GH200 had 147 GB RAM available on 2026-12-18 (production holds ~377 GB); the 188 GB Q4 mmap for G8 will page. Raise before G8.
