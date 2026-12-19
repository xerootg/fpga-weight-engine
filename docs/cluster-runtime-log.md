# Cluster runtime (tracks P and H) on fwe-engine: run log

## HANDOFF (2026-12-19, engineer B)

- Merged: #50 P1 d195e03 (`LayerCache` trait, `HybridLayerCache` + `Qwen4Cache` impls, `SeqState<C: LayerCache>`).
- In flight: none.
- Next: **P2** (`ModelRunner` and `DraftHead` traits; both runners implement them; `ActiveEngine` replaced by `Engine<R>` behind `EngineHandle`; `EngineSeq` removed), then P3, P4, P5, P6, P7, P8, H1, H2a, H2b (stop before H3).
- Worktree: `~/repos/fwe-cr-wt`; gate logs under `~/fwe-cr-runs/<date>-<branch>/`.
- Open questions / gaps: Qwen3.8 and Qwen4 weights are not on the laptop or any allowed box (Qwen 256-token md5 NOT run; raised with the main agent in the P1 report; proven unchanged via existing snapshot/rollback tests plus the synthetic tiny Qwen4 solo/interleave test).
- Smells spotted:
  - `crates/runtime/src/qwen4_model.rs:1488,1627,1769,1858,1870,3191`: `Qwen4Runner` mutates `Qwen4Cache`'s `poisoned` and `seq_len` fields directly rather than through owner transition methods on `Qwen4Cache`.
  - `crates/runtime/src/cache.rs:501` vs `crates/runtime/src/qwen4_model.rs:480`: `HybridLayerCache::restore_trunk` refuses poisoned caches until `reset()`, whereas `Qwen4Cache::restore_trunk_filtered` clears `poisoned` on a host restore.

One line per merged PR (merge SHA, gate digest or test names, review rounds, hours), one line per failed gate (first difference). Newest last.
Brief: `cluster-runtime-brief-tracks-p-h.md`.

- 2026-12-19 P1 MERGED #50 d195e03. `fwe_runtime::cache::LayerCache` (`HybridLayerCache`, `Qwen4Cache`) + `SeqState<C: LayerCache>`; gates: `cache::tests::hybrid_cache_implements_layer_cache_snapshot_rollback_and_footprint`, `qwen4_model::tests::qwen4_cache_implements_layer_cache_contract`, `serve::tests::interleaved_conversations_equal_their_solo_runs`, five gates PASS x86_64 + aarch64 CI. Qwen md5: NOT run, no weights on an allowed box. Two subagent rounds. ~0.85 h.
