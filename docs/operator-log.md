# fwe-operator (track O): run log

## HANDOFF (2026-12-19, engineer O)

- Merged in `xerootg/fwe-operator`:
  - #1 O1 `141f926` (workspace `fwe-place`, `fwe-operator-api`, `fwe-operator`; `kube` 5.3.0 / `k8s-openapi` 0.29.0 `v1_35` / `schemars` 1.2.3; single-literal CRD API group `fwe.xerootg.github.io/v1alpha1`; `crdgen` + committed `deploy/crds/*.yaml`; amd64 + arm64 CI five gates).
- In flight: none.
- Next: **O2** (`fwe-place` port of `f53place` calling `fwe_core::expert_bank`, byte-equal `plan.json` on synthetic GGUF and K3XS models, 78,000 MiB bank slot counts 8,912 / 421 / 204), then **O4**, **O3**, **O5**, **O6** (stop before O7).
- Open questions / blockers: none (`API_GROUP` decided by Haley as `fwe.xerootg.github.io`, version `v1alpha1`).
- Smells spotted:
  - `kube-derive` 5.3.0 emits an unannotated `.expect("valid JSONSchemaProps from schemars schema")` inside generated `impl CustomResourceExt for <Root>` (`crates/fwe-operator-api/src/lib.rs:208` isolates `#![allow(clippy::expect_used)]` to `mod crds`).

One line per merged PR (merge SHA, gate digest or test names, review rounds, hours), one line per failed gate (first difference). Newest last.

- 2026-12-19 O1 MERGED #1 141f926. Workspace (`fwe-place`, `fwe-operator-api`, `fwe-operator`), `API_GROUP = "fwe.xerootg.github.io"` (`v1alpha1`), `crdgen` + `deploy/crds/*.yaml`; gates: `fwe_operator_api::tests::committed_crds_equal_generated_output`, `fwe_operator_api::tests::all_crds_share_single_api_group_and_version_constants`, `fwe_operator::tests::bundled_crd_stream_round_trips_all_four_crds`, `fwe_place::tests::parse_set_skips_ascii_blank_lines_and_rejects_invalid_syntax`, five gates PASS amd64 + arm64 CI. Two independent review rounds. ~0.55 h.
