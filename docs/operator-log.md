# fwe-operator (track O): run log

## HANDOFF (2026-12-19, engineer O)

- Merged in `xerootg/fwe-operator`:
  - #1 O1 `141f926` (workspace `fwe-place`, `fwe-operator-api`, `fwe-operator`; `kube` 5.3.0 / `k8s-openapi` 0.29.0 `v1_35` / `schemars` 1.2.3; single-literal CRD API group `fwe.xerootg.github.io/v1alpha1`; `crdgen` + committed `deploy/crds/*.yaml`; amd64 + arm64 CI five gates).
  - #2 O2 `13c341b` (`fwe-place` port of `f53place` calling `fwe_core::expert_bank::BankGeometry::plan` pinned to `fwe-engine` `15c475c6`; byte-equal `plan.json`, `.set`, and `.idx` across five synthetic GGUF and K3XS suites; `8,912 / 421 / 204` slots at `78,000 MiB`).
- In flight: none.
- Next: **O4** (`FweNode` status, NFD label snapshot, `Probed` condition, probe output parsed from committed fixtures for `amdgpu`, `xe`, and `NVIDIA` only), then **O3**, **O5**, **O6** (stop before O7; coordinate `fwe probe-node` PR in `fwe-engine` per engineer B's note: own module under `crates/cli/src/`, share only `main.rs` subcommand table, check `origin/main` for `DeviceCapabilities`).
- Open questions / blockers: none.
- Smells spotted:
  - `kube-derive` 5.3.0 emits an unannotated `.expect("valid JSONSchemaProps from schemars schema")` inside generated `impl CustomResourceExt for <Root>` (`crates/fwe-operator-api/src/lib.rs:208` isolates `#![allow(clippy::expect_used)]` to `mod crds`).
  - `fwe-engine` `crates/core/src/expert_bank.rs:24`: public module rustdoc links private `[`ExpertBank::protect`]`, tripping `RUSTDOCFLAGS="-D warnings"` if `fwe-core` docs are built without `--no-deps`.
  - `fwe-engine` `crates/core/src/expert_bank.rs:256-263`: `BankGeometry::plan` rejects zero-slot groups with `BankError::GroupTooSmall` (requiring `n_used >= 1`), whereas the placement tool permits uncached (`0`-slot) groups when a bank budget is small or zero (`fwe-place` handles this via single-group `BankGeometry::plan` fallback).

One line per merged PR (merge SHA, gate digest or test names, review rounds, hours), one line per failed gate (first difference). Newest last.

- 2026-12-19 O1 MERGED #1 141f926. Workspace (`fwe-place`, `fwe-operator-api`, `fwe-operator`), `API_GROUP = "fwe.xerootg.github.io"` (`v1alpha1`), `crdgen` + `deploy/crds/*.yaml`; gates: `fwe_operator_api::tests::committed_crds_equal_generated_output`, `fwe_operator_api::tests::all_crds_share_single_api_group_and_version_constants`, `fwe_operator::tests::bundled_crd_stream_round_trips_all_four_crds`, `fwe_place::tests::parse_set_skips_ascii_blank_lines_and_rejects_invalid_syntax`, five gates PASS amd64 + arm64 CI. Two independent review rounds. ~0.55 h.
- 2026-12-19 O2 MERGED #2 13c341b. `fwe-place` planner port linked against `fwe_core::expert_bank` (`15c475c6`); gates: `fwe_place::tests::bank_slots_reproduce_78000_mib_ud_q2_k_xl_counts` (`8912 / 204 / 421`), `three_boxes_gguf_plan_json_and_sets_are_byte_equal_to_python`, `k3xs_and_gguf_produce_identical_byte_equal_plan_json_and_indices`, `overlap_tail_plan_json_is_byte_equal_to_python`, `layer_subset_and_decode_plus_prompt_plan_json_is_byte_equal_to_python`, `unserved_combo_and_gate_up_mismatch_plan_json_is_byte_equal_to_python`, five gates PASS amd64 + arm64 CI. Three independent review rounds. ~0.95 h.
