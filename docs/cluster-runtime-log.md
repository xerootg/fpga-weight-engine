# Cluster runtime (tracks P and H) on fwe-engine: run log

## HANDOFF (2026-12-19, engineer B)

- Merged: #50 P1 d195e03 (`LayerCache` trait, `HybridLayerCache` + `Qwen4Cache` impls, `SeqState<C: LayerCache>`), #53 P2 ed641a7 (`ModelRunner` and `DraftHead` traits, `Qwen35Runner` + `Qwen4Runner` impls, `Engine<R, M, D>` + `EngineHandle`, `ActiveEngine` and `EngineSeq` removed).
- In flight: **P3** (`StageDigest` trait with fork FNV basis `1469598103934665603` + `fwe generate --stage-digests`) on branch `stage-digest-trait` in `~/repos/fwe-cr-wt`.
- Next: **P3**, then P4, P5, P6, P7, P8, H1, H2a, H2b (stop before H3).
- Worktree: `~/repos/fwe-cr-wt`; gate logs under `~/fwe-cr-runs/<date>-<branch>/`.
- Open questions / gaps: Qwen3.8 and Qwen4 256-token md5 runs in the first M2 GPU window on the GH200 by the main agent; marked `NOT run` here and in PR bodies.
- Smells / follow-ups spotted:
  - `crates/runtime/src/qwen4_model.rs:1577,1688,1811,3108`: `Qwen4Runner` mutates `Qwen4Cache`'s `poisoned` and `seq_len` fields directly rather than through owner transition methods on `Qwen4Cache`.
  - `crates/runtime/src/cache.rs:501` vs `crates/runtime/src/qwen4_model.rs:467`: `HybridLayerCache::restore_trunk` refuses poisoned caches until `reset()`, whereas `Qwen4Cache::restore_trunk_filtered` clears `poisoned` on a host restore.
  - `crates/cli/src/engine.rs:1170`: when a Qwen4 GGUF sets `nextn_predict_layers = 1` in metadata without `nextn.*` tensors (`!model.has_mtp()`), `Qwen4Runner::new_boxed` still allocates unused host `mtp_kv` and `mtp_indexer` buffers from `model.config()`.

One line per merged PR (merge SHA, gate digest or test names, review rounds, hours), one line per failed gate (first difference). Newest last.
Brief: `cluster-runtime-brief-tracks-p-h.md`.

- 2026-12-19 P1 MERGED #50 d195e03. `fwe_runtime::cache::LayerCache` (`HybridLayerCache`, `Qwen4Cache`) + `SeqState<C: LayerCache>`; gates: `cache::tests::hybrid_cache_implements_layer_cache_snapshot_rollback_and_footprint`, `qwen4_model::tests::qwen4_cache_implements_layer_cache_contract`, `serve::tests::interleaved_conversations_equal_their_solo_runs`, five gates PASS x86_64 + aarch64 CI. Qwen md5: NOT run, no weights on an allowed box. Two subagent rounds. ~0.85 h.
- 2026-12-19 P2 MERGED #53 ed641a7. `fwe_runtime::runner::{ModelRunner, DraftHead}` (`Qwen35Runner`, `Qwen4Runner`), `Engine<R, M, D>` + `EngineHandle` (`ActiveEngine` and `EngineSeq` removed, `--call-trace` via capability method); gates: `engine::tests::trunk_only_runner_works_behind_engine_handle_without_draft_head`, `engine::tests::qwen35_and_qwen4_engines_verify_speculation_and_call_trace_capability`, `model::tests::qwen35_runner_project_logits_invalidates_scratch_across_swap_and_mtp_draft`, `serve::tests::interleaved_conversations_equal_their_solo_runs`, loopback HTTP suite, five gates PASS x86_64 + aarch64 CI. Qwen md5: NOT run, no weights on an allowed box. Two subagent rounds. ~1.1 h.
