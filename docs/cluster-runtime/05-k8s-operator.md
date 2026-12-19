# 05. fwe-operator: running fwe-engine on the home cluster

Written Saturday 2026-12-19 (US Pacific) for Haley's question "the cluster is kubernetes based, so maybe
we need a fwe-operator too". Design only: nothing here is built. Every factual claim cites a file and line
or a URL; anything I could not check is marked **unverified**. Box names are used, no hostnames or
addresses (this notes repo is private; the content will be distilled into a public plan, and
`fwe-engine/AGENTS.md:63` forbids network details in the public repos anyway).

Paths: `argo-things/` is `~/repos/argo-things` (the local checkout sits on branch `revert-269`;
`configs/kimi-k3-gh200/router.yaml` is on `origin/main` since PR #277, read from the worktree
`~/repos/argo-wt-llm-router`), `fwe/` is `~/repos/fwe-engine` (main `da59cc9`), `k3s/` is
`~/repos/kimi-k3-spark`, `fork/` is `~/repos/llama-fork-bankinv`, `plan` is
`fwe-notes/docs/glm-on-fwe-plan-2026-12-18.md`, `brief` is `fwe-notes/docs/glm-on-fwe-baseline-brief.md`.

## 0. Short version

- **Yes, build one, but small and late.** Today's "runtime state" is a 434-line Deployment manifest with
  about sixty environment knobs per box, hand-copied placement set files on hostPath, replicas as a
  live `kubectl scale` knob that Argo is told to ignore, and a canary that is a shell script run inside a
  lock-file window. An operator turns the parts that are *computed* (digests, placement sets, canary
  verdict, router preference) into reconciled state, and leaves the parts that are *decided* (which
  model, which quant, which boxes, how many slots, which clients) in Git.
- **Three CRDs, one controller binary, Rust with `kube` 5.x.** `FweModel` (files, quant, store,
  digests), `FweServing` (model, slots, client classes, per-node backend, canary and router switch),
  `FweExpertPlacement` (routing trace, bank sizes, box sets; a Rust port of `f53place.py`). Node
  capability is a status object the controller fills from NFD labels plus a probe Job, not a fourth CRD
  the user writes.
- **llm-router stays the data plane.** The operator writes its ConfigMap (backend order, reserve,
  preference) and restarts it through a config-hash annotation; the exact-digest canary decides when a
  backend enters that list. Nothing in llm-router needs to learn Kubernetes.
- **Order:** it must not block M1 or M2. The first operator PRs (scaffold, `FweModel`, node discovery)
  need no production box and can run in CI and on the gpu node; `FweServing` only becomes real at the
  plan's SV19/SV20 (canary harness and first box, M5), where it *replaces* the hand-run canary rather
  than adding a second one. About 16 agent-hours of planned PRs plus about 6 of fix PRs, zero production
  windows of its own (it rides SV20's and SV21's).
- **Licence question for Haley (section 12):** AGPL-3.0 like llm-router and dash-operator (it is a
  network service), or GPL-3.0 like fwe-engine (if it links `fwe-formats` for the store verification,
  GPL-3.0 code can be used in an AGPL-3.0 program, but not the other way round without relicensing).

## 1. How production is deployed today (what the operator would own, and what it must not touch)

### 1.1 The Spark server (`argo-things/configs/kimi-k3/glm53-spark.yaml`)

| Fact | Where |
|---|---|
| One `Deployment`, `replicas: 1`, `strategy: Recreate`, one pod per box, pinned by `nodeSelector` on the node hostname, `runtimeClassName: nvidia`, GPU taint toleration | `glm53-spark.yaml:19-48` |
| `terminationGracePeriodSeconds: 300` and a `preStop` that sends SIGINT and waits, because the server as PID 1 ignores SIGTERM and a SIGKILL left ~100 GB of mlocked memory lingering for 15 min | `glm53-spark.yaml:44-56, 84-86` |
| The image is a digest-pinned tag from `kimi-k3-spark`'s CI, with ten to twenty lines of comment per bump saying which patches act and what the canary measured | `glm53-spark.yaml:51-68` |
| Model shards, K3XS expert store and snapshot are `hostPath` mounts under `/srv/glm-5.3-flash/{q2,store,snapshot}` on the box; the client-class file is a `Secret` mounted read-only | `glm53-spark.yaml:393-434` |
| About sixty `LLAMA_*` / `GGML_*` env knobs, each with its measurement in a comment: expert store path, snapshot, LFU half-life, second chance, split GEMV, elastic KV, client classes, slot reserve | `glm53-spark.yaml:175-360` |
| The remote expert tier is **commented out**: `LLAMA_EXPERT_STORE_REMOTE`, `_REMOTE_SET` (set files per box), `_REMOTE_DEADLINE_US`, `_REMOTE_ROWS`, and the `placement` hostPath | `glm53-spark.yaml:361-375, 403-404, 431-433` |
| Probes: `startupProbe` on `/health` for up to an hour (120 x 30 s), `readinessProbe` on `/health` | `glm53-spark.yaml:380-386` |
| Resources: requests 12 CPU, 48 Gi, `nvidia.com/gpu: 1`; limits only the GPU | `glm53-spark.yaml:387-392` |
| Argo ignores `/spec/replicas` on every Deployment in the app, so `kubectl scale` is the live knob for canaries and windows | `argo-things/apps/90-kimi-k3/` Application manifest, `ignoreDifferences` + `RespectIgnoreDifferences=true` |

Note for the task text: the current manifest has no `remote.conf` ConfigMap. The fork's current form of
the remote tier is a box config file, `LLAMA_EXPERT_STORE_REMOTE_CONFIG=<path>`, one `box name= addr= set=
deadline_us= rows= weight=` line per box, at most 64 boxes (`fork/src/llama-moe-remote.h:45-70`,
`fork/src/llama-moe-cache.cpp:2550-2565`). The GH200 manifest never had the tier.

### 1.2 The GH200 server (`argo-things/configs/glm53-gh200/llama-server.yaml`)

Same shape: node-pinned Deployment, `runtimeClassName: nvidia`, two taints tolerated (GPU and the
remote zone), 300 s grace, SIGINT `preStop`, `ulimit -c 0` because a 270 GB core dump once filled the
root disk and evicted the pod (`llama-server.yaml:33-96`); `--parallel 5 --ctx-size 5242880`, 189 GB
expert store in Grace memory, HBM tier 48000 MiB, batch-invariant decode (`llama-server.yaml:126-300`).
The box is on loan and is the failover, not a product box (memory `project_inference_platform_core.md`,
"GH200" bullet; `feedback_gh200_not_for_serving.md`).

### 1.3 Expert boxes (`glm-nuc2.yaml`, `glm-nuc3.yaml`, `k3x-nuc2.yaml`)

- `replicas: 0`, opt-in, `hostNetwork: true` on port 19600, `nodeSelector` on hostname plus the
  `kimi-k3/expert-node: "true"` label, `PreferNoSchedule` taint toleration (`glm-nuc2.yaml:13-26`).
- The served set is a **file argument** (`/placement/nuc2-ram.set`) from a read-only hostPath, and the
  box writes the set it actually serves to another hostPath (`K3X_SETOUT=/served/nuc2.served.set`) that
  someone then copies back to the Spark by hand ("Copy this actual advertised set back to Spark",
  `glm-nuc2.yaml:38, 64-66, 100-104`).
- `privileged: true` for `/dev/dri`, `IPC_LOCK`, `SYS_RESOURCE`, `gpu.intel.com/i915: 1`, memory request
  with **no limit** on purpose (memcg reclaim of GPU shmem corrupted rows) (`glm-nuc2.yaml:39-43, 81-85`;
  `k3x-nuc2.yaml:123-131`).
- Readiness reads `/proc/net/tcp` for a LISTEN socket instead of connecting, because the server accepts
  one client and probe connects would fill its backlog (`k3x-nuc2.yaml:38-41, 117-122`).
- A wrapper script refuses to start if the port is taken or `MemAvailable` is short, pins to P-cores
  and holds `/dev/cpu_dma_latency` (`k3x-nuc2.yaml:53-73`).

### 1.4 Routing: Traefik failover, then llm-router

- Traefik `TraefikService` failover: health check on an ExternalName alias of the GH200 Service every
  10 s, fallback to the Spark Service, also on 502-504 (`argo-things/configs/kimi-k3-gh200/failover.yaml:1-48`).
- Since PR #277 (2026-12-16) llm-router (`xerootg/llm-router`, Go, AGPL-3.0, 3,886 lines) sits in
  front of the GH200's public routes: polls each backend's `/slots` once a second, hysteresis 3 down /
  12 up on the GH200 and 2 up on the Spark, reserve one slot for Juno's key, size-fit by body bytes / 3 +
  `max_tokens`, queue up to an hour, prompt-cache affinity, **one replica on purpose** because the queue
  and the sent-but-unseen count live in process (`configs/kimi-k3-gh200/router.yaml:1-40, 77-114`;
  `llm-router/README.md` "Health first" to "Graceful shutdown"; `llm-router/LICENSE:1`).
- Backend order is static in the ConfigMap: GH200 Q4 preferred, Spark Q2 spill (`router.yaml:81-114`).
  Juno, the RE workbench and hef-posters still call the GH200 Service directly (`router.yaml:6-8`).

### 1.5 What fwe offers the operator today

- `fwe serve` answers `/health` without a key, and `/v1/models`, `/props` (`total_slots`, `n_ctx`),
  `/slots` (`id`, `is_processing`, `n_ctx` per slot, the three fields llm-router reads), chat and
  legacy completions (`fwe/crates/cli/src/serve/routes.rs:80-158`; `llm-router/README.md`
  "llama-server requirements").
- CLI: `pack-experts`, `inspect-store`, `verify-store` (ES1, merged as fwe #42), `generate` with
  `--logits-fnv --stage-digests` planned in G7, `verify-nvrtc` (fwe #38), `serve`
  (`fwe/crates/cli/src/main.rs:71-106`; brief §5 rows ES1, G7).
- No `/metrics` yet (plan SV16), no snapshot-on-SIGINT yet (plan SV18), no canary harness yet (plan
  SV19). The operator depends on those three; it does not replace them.

### 1.6 Cluster facts the design leans on

- RKE2 at `v1.35.9+rke2r1` (`argo-things/configs/system-upgrade-controller/agent-plan.yaml:49`), so
  the GA `resource.k8s.io` DRA API (GA in 1.34, kubernetes.io blog 2025-09-01) is available, see §9.
- The only NFD is the one the AMD GPU operator chart installs, and it runs on every amd64 node so that
  the Intel plugin's `NodeFeatureRule` works too (`argo-things/apps/06-amd-gpu-operator/values.yaml:4-12`,
  chart `v1.4.1` per the Application manifest). A custom `NodeFeatureRule` already labels an AMD iGPU
  by PCI id (`configs/amd-gpu-nfd-override/nfd-rule.yaml:6-28`).
- Intel: `intel-device-plugins-gpu` chart `0.37.1`, `sharedDevNum: 4`, advertises `gpu.intel.com/i915`
  (`apps/07-intel-gpu-device-plugin/values.yaml:1-6`). NVIDIA: device plugin with four time-sliced
  replicas on the GH200 (the GH200 node's config dir in argo-things, `gpu-smoke-test.yaml:13`),
  `nvidia.com/gpu=present:NoSchedule` taint and `nvidia.com/gpu.present=true` label (same dir,
  `rke2-config.yaml:14-18`).
- argo-things PR CI renders every app base against head and runs kubeconform plus conftest house rules
  (memory `project_argo_things_ci.md`), so CRD instances in Git get schema-checked if the CRD is in the
  datree catalog or vendored into the check.
- The DASH power tool is agreed as "one in-cluster deployment serving MCP + Prometheus `/metrics`,
  code and image in its own public AGPL-3.0 repo (`xerootg/dash-operator`), argo-things holds only
  manifests, Secret and ServiceMonitor, must also run from the laptop as break-glass" (memory
  `project_evo_x5_pro.md`, "Design agreed in principle 2026-12-18" and "Repo created"). The same
  pattern fits fwe-operator exactly, including the break-glass mode (section 5.6).
- Boxes (memory files; **the 4060 Ti's memory size is inconsistent**: the task says 16 GB,
  `project_gpu_node_4060ti.md` line 9 says "RTX 4060 Ti 8 GB (10de:2803, AD106)"; PCI id `2803` is the
  16 GB part in my recollection, **unverified**, check `nvidia-smi` on the node before sizing anything):
  Spark GB10 sm_121 128 GB unified about 220 GB/s; GH200 sm_90 96 GB HBM + 441 GB host, 64 KiB pages;
  nuc1/nuc2 Arrow Lake-H iGPU 64 GB; EVO-X5 Pro gfx1151 192 GB, BIOS currently fixes 128 GB as GPU
  memory so the OS sees 61 GB and GTT is 31 GB (`project_evo_x5_pro.md`, "Findings on the installed
  system"), not yet in the cluster; gpu node RTX 4060 Ti, time-sliced x4, busy production node
  (`project_gpu_node_4060ti.md:9-12`).

## 2. What an operator would fix, and what it would not

Problems visible in the manifests, each with the mechanism that would own it:

| Today | Cost | Operator mechanism |
|---|---|---|
| Model files, store and snapshot are hostPaths that a human verified once ("REQUIRE verified v1 store and full snapshot BEFORE first serving start", `glm53-gh200/llama-server.yaml:8-9`) | a wrong or half-copied store is found at first start, an hour in | `FweModel` status carries per-file digests; a verify Job runs `fwe verify-store` and `inspect-gguf` on the node; `FweServing` refuses to roll a pod whose node does not report `Verified` for that model |
| Sixty env knobs per box, in two manifests that drift | every knob is a review item; the GH200 and Spark lines disagree in places the comments have to explain | fwe has far fewer knobs by design (the plan drops or translates each line "on purpose", plan §5 SV21); the ones that remain are typed fields of `FweServing.spec.backends[]`, validated by CRD schema |
| `replicas` as a live knob behind `ignoreDifferences` | Git does not say what runs; a sync after a window can surprise | the operator owns the Deployment; `FweServing.spec.phase` (`Parked`, `Canary`, `Serving`) is the Git-side intent, the Deployment's replicas are derived |
| Canary = a shell script in a lock-file window, verdict in a ledger file (`plan §8.2-8.4`) | the verdict never reaches the router; switching the router is a second PR | `FweServing.status.canary` holds the digest table result; the router ConfigMap is rewritten only on `Pass` |
| Placement sets computed on a laptop, copied to a hostPath, served set copied back by hand (`glm-nuc2.yaml:64-66`) | the host's set and the box's served set can disagree; nothing checks | `FweExpertPlacement` computes the sets, publishes them as a ConfigMap (a few MB: 42 layers x 256 experts x "L E\n" is under 1 MB per box) and compares each box's advertised set against its plan |
| Node facts live in memory files and manifest comments | the EVO-X5's 128 GB carve-out or the GH200's 64 KiB pages are discovered by a failing pod | node status from NFD labels plus a probe Job: vendor, driver, VRAM/GTT, page size, measured bandwidth |
| Rollback = revert a PR and wait for Argo (`plan §8.5`) | fine at five minutes; the plan requires a rehearsed rollback under ten | `kubectl patch fweserving ... phase=Parked` flips the router back in seconds; the Git revert follows |

What it must **not** do:

- Decide model, quant, slot count, client classes, bank sizes, which boxes exist. Those are Git intent,
  reviewed in argo-things PRs with the CI render diff.
- Touch the fork's Deployments. The plan's safety rules (`plan §8.1`) keep the fork manifests
  untouched until SV20; the operator manages fwe Deployments only, and the cutover is two replica
  numbers where the fork side is still a plain Deployment.
- Replace llm-router or Traefik. See section 8.
- Write to Git. GitOps direction is one way (section 6).
- Run on a production node itself. The controller is a small amd64 pod on an ordinary worker, like
  gotify-mcp (`argo-things/configs/gotify-mcp/deployment.yaml`).

## 3. CRDs

Group `fwe.xerootg.dev/v1alpha1` (placeholder; any domain Haley owns). Three kinds the user writes,
plus a status-only view of nodes. Sketches are YAML with the fields that matter; full schemas come out
of `kube-derive` + `schemars`.

### 3.1 `FweModel`: what the bytes are

```yaml
apiVersion: fwe.xerootg.dev/v1alpha1
kind: FweModel
metadata: {name: glm-5-3-flash-q2, namespace: kimi-k3}
spec:
  family: glm5            # fwe ActiveEngine; validated enum
  quant: UD-Q2_K_XL       # label; the GGUF tensor types are checked, not trusted
  files:
    - {path: GLM-5.3-Flash-UD-Q2_K_XL-00001-of-00004.gguf, sha256: "..."}
    - ...                 # mmproj too, when vision lands (plan SV23-25)
  store:                  # optional; absent for a dense model
    path: glm53flash-q2.k3xs
    format: k3xs-v1
    sha256: "..."
  snapshot: {path: glm53flash-q2.k3sn, optional: true}
  roots:                  # where the bytes may live, per node; hostPath today, PVC later
    - {node: spark, hostPath: /srv/glm-5.3-flash/q2, storeHostPath: /srv/glm-5.3-flash/store}
    - {node: gh200, hostPath: /srv/glm-5.3-flash/q4, ...}
status:
  nodes:
    - node: spark
      verified: true
      verifiedAt: ...
      storeVerify: "fwe verify-store: 42 layers, 10752 records, ok"
      ggufTypes: "blk.*.ffn_*_exps: IQ2_XS/IQ3_XXS/IQ4_XS, spine Q5_K/Q6_K"   # from inspect-gguf
  conditions: [{type: Verified, status: "True"}]
```

Digests are **per file**, not per model, because the shards are 100 GB each and a re-hash on every
reconcile is not acceptable: the verify Job hashes once, writes the result with the file's size and
mtime into status, and re-verifies only when size or mtime change (the same rule `f53place` uses for
its store index, which trusts the `.json` sidecar, `k3s/tools/glm53/flash/f53place.py:196-209`). The
plan's `verify-store` gate is exactly this check on the K3XS store (brief §5 ES1).

`roots` is the honest part: the model is **not** a PVC today and will not be for a while. The NAS copy
to local NVMe is a `Job` in the existing manifests (`argo-things/configs/kimi-k3/README.md`, "Pieces"
table, `download-job.yaml`), and the Spark's NVMe is the only place the bytes can be served from
(`README.md` "Weights over the LAN are 40-90x slower than the local NVMe"). The operator does not
move bytes; it records where they are and whether they are right.

### 3.2 `FweServing`: one server on one or more boxes, with its canary and its place in the router

```yaml
kind: FweServing
metadata: {name: glm-flash, namespace: kimi-k3}
spec:
  phase: Canary                 # Parked | Canary | Serving ; the only field a window changes
  router: {configMap: glm-router, backendOrder: [gh200, spark]}
  clients:
    classesSecret: glm53-client-classes   # mounted, as today (glm53-spark.yaml:345-358)
    apiKeySecret: kimi-api-key
  backends:
    - name: spark
      node: spark                         # nodeSelector by hostname label, as today
      model: glm-5-3-flash-q2
      image: ghcr.io/xerootg/fwe-engine@sha256:...
      compute: {kind: cuda, arch: sm_121}  # cuda | hip | level-zero | cpu ; one per backend
      slots: {count: 5, ctxPerSlot: 204800, reserve: 1}
      bank: {hostMiB: 58000, hbmMiB: 0, lfuHalfLife: 262144, secondChance: 3}
      expertPlacement: glm-flash-nucs      # optional FweExpertPlacement
      resources: {cpu: "12", memory: 48Gi, gpu: {resource: nvidia.com/gpu, count: 1}}
      runtimeClassName: nvidia
      canary:
        golds: glm-flash-spark-golds       # ConfigMap: prompt -> expected digest chain (plan SV19)
        soakHours: 24
    - name: gh200
      ...
      compute: {kind: cuda, arch: sm_90}
      slots: {count: 5, ctxPerSlot: 1048576, reserve: 1}
      bank: {hostMiB: 189360, hbmMiB: 48000}
status:
  backends:
    - name: spark
      deployment: fwe-glm-flash-spark
      ready: true
      canary: {result: Pass, digestsChecked: 12, at: ..., report: "..."}
      inRouter: true
  conditions: [...]
```

Design points:

- **`phase` is the only field a window changes**, and it changes in Git (one-line PR) or, during a
  window, by `kubectl patch` with Argo told to ignore `/spec/phase` exactly as it ignores replicas today.
  Everything else is a reviewed PR. `Parked` = Deployment at zero replicas, backend removed from the
  router. `Canary` = Deployment up, canary Job runs, backend stays out of the router until `Pass`;
  on `Pass` the operator enters it **last** in the router's backend list with `reserve_slots` equal to
  `slots.reserve` so it only takes spill, and starts the soak clock (`plan §5 SV20`: "24 h behind
  llm-router with the other box on the fork"). `Serving` = after soak, the backend takes its place in
  `backendOrder`.
- **One Deployment per backend**, generated, with the fork-era safety lines carried over by the
  operator, not by hand: `Recreate`, 300 s grace, a `preStop` that sends SIGINT (fwe SV18 handles it:
  stop accepting, flush, snapshot, exit inside 30 s), `ulimit -c 0`, `IPC_LOCK`, `startupProbe` on
  `/health` for an hour, hostPath mounts from `FweModel.spec.roots[node]`. The template is one Rust
  function with a golden-file test, so a review reads a diff of one YAML, not two.
- **`compute.kind` per backend** is how the "one runtime, plug-in hardware" decision shows up in the
  cluster: the same image (the plan's B3 image is arm64 and amd64, brief §5 B3) with a different
  device resource and runtime class: `nvidia.com/gpu` + `runtimeClassName: nvidia` for cuda;
  `amd.com/gpu` from the AMD GPU operator for hip (the operator is installed, `apps/06-amd-gpu-operator`);
  `gpu.intel.com/i915` for level-zero, with the `privileged` + `/dev/dri` reality of
  `glm-nuc2.yaml:39-43` until the Intel plugin's cgroup allow is enough for Level Zero (**unverified**
  for Arrow Lake-H on kernel 6.8; the K3 worker needed privileged).
- **`bank` and `slots`** are the few knobs fwe keeps; they are typed and validated (`reserve < count`,
  `hostMiB` under the node's reported memory minus a floor). Where the fork had sixty env lines the
  operator emits the fwe CLI flags it owns; a knob that is not in the schema does not exist, which is
  the "zero legacy, no mode switches" rule applied to deployment (brief §2.1).

### 3.3 `FweExpertPlacement`: from a routing trace to box sets

```yaml
kind: FweExpertPlacement
metadata: {name: glm-flash-nucs, namespace: kimi-k3}
spec:
  model: glm-5-3-flash-q2
  routing:
    csv: {configMap: glm-flash-routing-csv}   # layer,expert,decode_selections,prompt_selections
    rank: decode                              # or decode+prompt (f53place.py:212-222)
  bank: {mib: 45000, alignMiB: 2, overlapMiB: 22500}  # the host bank the sets are planned against
  boxes:
    - {name: nuc2, node: nuc2, budgetGiB: 49.3, compute: {kind: level-zero}}
    - {name: nuc3, node: nuc3, budgetGiB: 24.0, combos: [[17, 18]]}
status:
  plan:
    bankSlots: [{types: [17,18,23], recordBytes: ..., slots: 8912, of: 10752}, ...]
    coverage: {bank: 0.87, boxes: {nuc2: 0.07, nuc3: 0.03}, nvme: 0.03, nvmeIfBoxDown: {...}}
  sets:
    nuc2: {configMap: glm-flash-nucs-nuc2-set, records: 2210, bytes: 52900000000, sha256: "..."}
  served:
    nuc2: {matchesPlan: true, advertisedAt: ...}
```

The algorithm is a port of `f53place.py`, which already exists with a reference and a test suite
(`k3s/tools/glm53/flash/f53place.py`; tests `test_f53place.py` with synthetic GGUF and K3XS models,
README `k3s/tools/glm53/flash/README.md:392-451`): group layers by record layout and size the bank
per group with `pad(stride * (n + 1), align) <= share` (`f53place.py:227-240`), predict the decaying-LFU
bank as each group's most selected experts (`:251-260`), the valve's overlap tail per group
(`:263-284`), two-pass disjoint assignment hottest-per-byte first to the eligible box with the lowest
load per budget byte (`:292-319`), coverage including "NVMe if one box is down" (`:322-328, 400-410`).
Port rule: the Rust port's `plan.json` must be byte-identical to the Python's on the test models (a
math port with a reference, 0.5 to 1.5 h, `plan §1.2`). The bank model in it is the **fork's**
(`llama-moe-cache.cpp`); fwe's own bank (ES2 in `fwe/crates/core/src/expert_bank.rs`, brief §5 ES2:
groups, slots, decaying LFU with second chance, byte-stride slots) should expose the same slot
arithmetic as a pure function so the placement crate calls it instead of re-deriving it. That is the
one place the operator links fwe code (section 7).

The routing CSV comes from `trace_hist_resync.py --csv` over the production trace (README `:394-395`);
the trace itself is production data that never enters a public repo (brief §5 ES2, "never commit
it"). The CSV is a histogram, 42 x 256 rows, fine as a ConfigMap in argo-things or produced by a Job
on the Spark from `LLAMA_EXPERT_STORE_TRACE` / fwe's equivalent.

The sets are the contract between the host and the boxes. fwe's remote tier (plan ER1 to ER3, "off in
production today", `plan §5 Later`) takes a set file per box as the fork does
(`llama-moe-remote.h:50-55`), so the operator publishes `<box>.set` as a ConfigMap mounted into both
the host pod and the box pod, and compares the box's advertised set (the K3X `_SETOUT` idea,
`glm-nuc2.yaml:64-66`) with the plan: a mismatch is a condition, not a silent copy.

### 3.4 Node capability: status, not a CRD the user writes

A `FweNode` object per cluster node that has a GPU label or is listed in any `FweServing`, created
and owned by the operator:

```yaml
kind: FweNode
metadata: {name: <evo-x5 node name>}
status:
  arch: amd64
  vendor: amd                     # from NFD labels: feature.node.kubernetes.io/pci-1002.present, amd-gpu
  driver: amdgpu
  device: {pciId: "1002:xxxx", name: gfx1151}
  memory: {systemBytes: ..., vramBytes: ..., gttBytes: ..., pageSize: 4096}
  bandwidth: {gpuGBps: 0, cpuGBps: 0, measuredAt: null}   # filled by the probe Job
  deviceResource: amd.com/gpu
  runtimeClassName: null
  conditions: [{type: Probed, status: "False", reason: "NoProbeYet"}]
```

Sources, in order of trust:

1. **NFD labels**, free: the chart already runs NFD on every amd64 node (`apps/06-amd-gpu-operator/values.yaml:8-12`),
   the Intel `NodeFeatureRule` labels `intel.feature.node.kubernetes.io/gpu=true`
   (`apps/07-intel-gpu-device-plugin/values.yaml:2-3`), the AMD rule matches vendor `1002`
   (`configs/amd-gpu-nfd-override/nfd-rule.yaml:14-28`). NFD does **not** run on arm64 today
   (`values.yaml:11-12` `nodeSelector: kubernetes.io/arch: amd64`), so the Spark and GH200 need either
   NFD on arm64 (the NFD images are multi-arch, **unverified** for this chart's pinned tag) or the
   probe below.
2. **sysfs from a probe DaemonSet or Job** (hostPath `/sys`, read-only, no privileges):
   - AMD: `/sys/class/drm/card*/device/mem_info_vram_total` and `mem_info_gtt_total`, bytes
     (kernel docs, https://docs.kernel.org/gpu/amdgpu/driver-misc.html). On Strix Halo there is no
     separate VRAM pool, the BIOS carve-out is what sysfs calls VRAM and the GTT limit is what the
     frameworks use, default about half of system RAM, raised with `amdgpu.gttsize` / `ttm.pages_limit`
     (ROCm Strix Halo system optimisation page, https://rocm.docs.amd.com/en/latest/how-to/system-optimization/strixhalo.html;
     llama.cpp issue 18159 shows `amdgpu.gttsize=98304 ttm.pages_limit=25000000`). The EVO-X5 today
     reports 131072 MiB VRAM and 31 GB GTT with 61 GB visible to the OS (`project_evo_x5_pro.md`),
     which is why this must be *measured*, not assumed from the 192 GB sticker.
   - Intel: on the laptop (xe driver, PCI `8086:7d55`) the device directory has `tile0/gt0`, `gt1`,
     `numa_node`, `local_cpulist` and **no** `mem_info_*` files (checked 2026-12-19 on this laptop,
     `/sys/class/drm/card0/device`). An iGPU has no local memory; the usable figure is system RAM
     minus the serving pod's own needs, and Level Zero `zeDeviceGetMemoryProperties` gives the
     device's view (**unverified** which value it reports for Arrow Lake-H under i915 versus xe on
     kernel 6.8; the NUC manifests use the `i915` resource name, `glm-nuc2.yaml:84`).
   - NVIDIA: NVML `nvmlDeviceGetMemoryInfo` through the device plugin's labels, or `nvidia-smi
     --query-gpu=memory.total` in the probe image; page size from `getconf PAGESIZE` (the GH200's
     64 KiB pages broke the prefill bank mapping, `glm53-gh200/llama-server.yaml:258-262`, and set the
     fwe B1 alignment, brief §5 B1).
3. **A bandwidth probe Job**, opt-in per node and never on a production node outside a window: `fwe
   bench-cpu` and `fwe bench-cuda` exist (`main.rs:84-85`); a `fwe probe-node` subcommand that prints
   one JSON line (device, VRAM/GTT, sustained read GB/s for 1 GiB, page size) is a 0.5 h fwe PR and
   the natural place for the fwe-side truth. The runtime already plans placement against
   `DeviceCapabilities` (`fwe/ARCHITECTURE.md:34`), so the probe should emit exactly that type's
   fields.

The scheduler **does not** use any of this to pick nodes. `FweServing.spec.backends[].node` is
explicit, because every box here is unique and the model bytes are on one NVMe. Node status exists so
the operator can refuse a backend that will not fit (`bank.hostMiB` above the measured memory,
`compute.kind: hip` on a node without `amd.com/gpu`) *before* a pod fails an hour into its store load,
and so the placement crate gets box budgets from measurement rather than from a TOML someone typed.

## 4. Reconcile loops

Each is one `kube_runtime::Controller` with `owns` on the children it creates and `watches` on the
objects it reads. All idempotent, all status-only on the CR; the children carry owner references so
deleting a CR garbage-collects its Deployments, Jobs and ConfigMaps.

| Controller | Watches | Creates / updates | Loop |
|---|---|---|---|
| `fwemodel` | `FweModel`, `FweNode`, its verify Jobs | a verify `Job` per (model, node) pinned to the node, hostPath read-only, `fwe inspect-gguf` + `verify-store` + sha256 per file; status per node | if status for (node) is missing or the recorded size/mtime differs from the Job's `stat`, run the Job; parse its one-line JSON result from the pod log; set `Verified`. Never two Jobs on one node at once (one node at a time, the K3 README's "two would not fit in RAM" lesson, `k3x-nuc2.yaml:43-46`). |
| `fwenode` | Nodes with a GPU label or named in a `FweServing`, NFD labels, probe Jobs | `FweNode` objects, a probe `Job` when `spec.probe: true` and the node is not `Serving` in any `FweServing` | label snapshot on every Node change; probe at most once a day; `Probed` condition |
| `fweplacement` | `FweExpertPlacement`, its `FweModel`, the routing CSV ConfigMap, box pods' advertised sets | one `ConfigMap` per box with the `.set`, status with the plan and coverage | recompute when the CSV, the bank spec or a budget changes; the plan is a pure function, so recompute is cheap and deterministic; publish only if the new set differs; compare advertised sets |
| `fweserving` | `FweServing`, its `FweModel`s, `FweNode`s, `FweExpertPlacement`s, its Deployments and canary Jobs, the router ConfigMap | one `Deployment` per backend, the canary `Job`, the router `ConfigMap` data, a hash annotation on the router Deployment's pod template | the state machine in §5 |

Rate limits: the Deployment template is regenerated from spec every reconcile and applied with
server-side apply and a fixed field manager, so hand edits to generated objects are overwritten (that
is the point) but `/spec/replicas` is **not** set when `phase` is unchanged, so a window's `kubectl
scale` to zero on an fwe Deployment holds until the phase changes (keeps today's practice working).

## 5. The serving state machine, the canary and rollback

```
Parked ──(phase: Canary)──> Loading ──(/health ok, store loaded)──> Canarying
Canarying ──(all digests equal)──> Soaking (in router, last, spill only)
Canarying ──(any digest differs)──> Failed (Deployment stays up for inspection, not in router)
Soaking ──(soakHours elapsed, no restarts, no 5xx from router metrics)──> Serving (in backendOrder)
any ──(phase: Parked)──> Parked (router entry removed first, then replicas 0)
```

- **Canary = the plan's SV19 harness, run as a Job by the operator.** SV19 is "canary harness and gold
  table (`canary-fwe.sh`, `gate.py`), parameterised, no box names in the public repo; a deliberately
  wrong digest exits nonzero" (`plan §5 SV19`). The operator's canary Job runs that image against the
  backend's Service with the gold ConfigMap mounted; exit code and the per-prompt digest table go into
  `status.backends[].canary`. The gold table itself lives in argo-things (box-specific values stay in
  argo-things and kimi-k3-spark, `plan §8.7`). What the canary checks on purpose, because each bit
  before: the auth and client-class flag, a late state read under slot churn, bank-size invariance
  (`plan §8.6`). The exactness contract is the plan's: a token's bytes do not depend on batch, bank
  size, slot or box (`plan §3`, "Rules that hold at every stage"), so the canary runs its prompts
  alone and then two at once and requires equality, which is what the fork's windows did (GH200 README
  "Reproducible batching", `glm53-gh200/README.md:19-21`).
- **Router switch only on Pass.** The operator edits the llm-router ConfigMap: adds the backend with
  `reserve_slots`, `fallback_slots`, `fallback_slot_ctx` derived from `slots`, appends it to the
  backend list for `Soaking`, moves it to its `backendOrder` position for `Serving`. llm-router reads
  its config at start (`llm-router/README.md` "Quick start" shows `-config`; I found no reload signal
  in the README, **unverified** whether it watches the file), so the operator bumps a
  `checksum/config` annotation on the router Deployment's pod template; the router restarts in under a
  second and fails `/readyz` for `shutdown.delay` first (`router.yaml:30-35, 149`), which is the same
  rollout llm-router already gets from an Argo sync today. In-flight streams finish (drain 2 h). This is
  the one place the operator writes to an object Argo also manages: Argo must `ignoreDifferences` on
  the router ConfigMap's `data.config.yaml` backends list, or, cleaner, the router's backends move
  out of the Git ConfigMap into an operator-owned one that the router mounts next to the static part
  (llm-router would need a two-file config or an include; a 0.5 h Go PR, see §8).
- **Rollback in seconds, then Git.** `kubectl patch fweserving glm-flash --type merge -p
  '{"spec":{"phase":"Parked"}}'` removes the backend from the router first and scales the Deployment
  to zero second. The fork Deployment is untouched throughout (it is not an operator child), so the
  "two replica numbers" cutover of `plan §8.5` becomes: fork Deployment replicas (hand or Git, as
  today) and `FweServing.spec.phase` (hand during the window, Git after). The rehearsal SV20 demands
  ("rollback done once in under ten minutes") is a `kubectl patch` and a timer.
- **Window discipline stays outside the operator.** Lock files, memory watchdog and health waits
  (`plan §8.2`) are the window script's. The operator will not scale the fork down to make room; a
  human (or the window script) does that first, and the `fwemodel` controller's refusal to run two
  verify Jobs on one node is the only resource arbitration it does.

### 5.6 Break-glass

Same requirement as the DASH tool ("must also run from the laptop as break-glass when the cluster is
down", `project_evo_x5_pro.md`): the binary gets a `fwe-operator render --serving glm-flash --from
dir/` subcommand that reads the CRs from files and prints the Deployments, ConfigMaps and the router
config it would apply. That is also the golden-file test for the templates and what the argo-things
CI render would call if the CRDs are vendored there (`project_argo_things_ci.md`: render base against
head, kubeconform, conftest).

## 6. Coexistence with Argo CD

- **Git owns intent: the CRs.** `FweModel`, `FweServing`, `FweExpertPlacement` instances live in
  `argo-things/configs/kimi-k3/`, synced by the existing `kimi-k3` Application, reviewed with the
  render diff. The CRDs themselves ship with the operator's chart or kustomize dir in a lower wave
  (like `06-*` operators in `argo-things/apps/`).
- **The operator owns runtime state: children and status.** Deployments, canary and verify Jobs, set
  ConfigMaps, `FweNode`. Argo never sees them as its own resources (no tracking label), so there is no
  drift to fight, except the two deliberate seams: `/spec/phase` on `FweServing` (ignoreDifferences,
  the replicas rule moved up one level) and the router backends list (§5).
- **Argo health for the CRDs**: a short Lua health check in the Argo ConfigMap mapping `Verified` /
  `Serving` conditions to Healthy, `Failed` canary to Degraded, so the Argo UI shows the serving state
  without reading status by hand. (Argo CD supports custom resource health via `resource.customizations`
  in `argocd-cm`; **unverified** which key the cluster's Argo chart version expects, check the pinned
  chart in `apps/01-argocd`.)
- **No operator writes to Git.** A `Pass` is status; promoting `phase: Soaking` to `Serving` is the
  operator's decision in status, and the next argo-things PR records `phase: Serving` so Git catches
  up. If the user wants Git to be the only mover, `spec.autoPromote: false` makes the operator stop at
  `Soaking` and wait for the PR; default on, because the plan's soak is already defined as a 24 h
  timer.

## 7. Rust with kube-rs, or Go

| | Rust (`kube` 5.2.0, `k8s-openapi` 0.29, `schemars` 1, docs.rs `kube/5.2.0`; Apache-2.0) | Go (`controller-runtime`, kubebuilder) |
|---|---|---|
| Reuse | links `fwe-formats` for K3XS store verification, GGUF header reading and the bank slot arithmetic from `fwe-core` (ES2), so "verified" means fwe's own check, not a re-implementation. The placement port shares types with fwe's remote tier (ER1). | re-implements the GGUF header reader (`f53place.py:111-153` is 40 lines, fine) and the store sidecar reader; cannot call `verify-store` except by running the fwe binary in a Job (which the design does anyway) |
| Style | matches the directive: crate firewalls (`fwe-place` pure, `fwe-operator` the only crate with kube and I/O), parse-don't-validate CRD types, thiserror, the five gates (`owner-rust-style` skill) | the owner has one Go repo (llm-router, 16 min to write per `plan §1.1`), so Go is not foreign |
| CRD generation | `#[derive(CustomResource, JsonSchema)]`, `kube::CustomResourceExt::crd()` to emit YAML; validation via schemars attributes | `controller-gen`, mature markers, webhook scaffolding |
| Controller runtime | `kube_runtime::Controller` with `owns`/`watches`, finalizers, server-side apply; smaller ecosystem for webhooks and leader election (the cluster runs one replica anyway) | everything, including conversion webhooks and envtest |
| Tests | `kube`'s mock client plus golden-file tests for templates; no envtest equivalent, so controller tests run against a kind cluster in CI or stay at the pure-function layer | envtest gives an API server in tests |
| Image | one static musl binary, multi-arch like fwe's B3 image | same |

**Recommendation: Rust.** The parts of the operator that carry risk are the pure parts (placement,
template, digest bookkeeping) and those are where linking fwe's own crates buys correctness; the
Kubernetes glue is thin, one replica, no webhooks, and `kube` 5 handles it. The 4,244-line Go router in
16 minutes says the agent can write either; the directive says firewalls and types, which Rust
enforces at compile time. Pin `kube` 5.2 / `k8s-openapi` 0.29 with the `v1_35` feature (the cluster
is 1.35.9); `schemars` 1 is a 2026 API change from 0.8, so copy the version triple from the docs.rs
page and do not mix.

Crates (workspace in `xerootg/fwe-operator`):

- `fwe-place`: the `f53place` port. Zero kube, zero I/O beyond `&[u8]` and iterators; depends on
  `fwe-core` (bank slot arithmetic) and `fwe-formats` (GGUF header, K3XS sidecar) by git dependency
  pinned to a fwe tag.
- `fwe-operator-api`: the CRD types, `JsonSchema`, `crd()` emission, a `cargo run --bin crdgen` that
  writes `deploy/crds/*.yaml`; a test asserts the committed YAML equals the generated one.
- `fwe-operator`: the controllers, the templates (one function per child kind with golden files),
  `render`, `/metrics`, `/healthz`, `/readyz`.

## 8. What llm-router becomes

- **It stays**, as the data plane: it already does the four things the operator must not re-invent
  (slot-aware placement, hysteresis, priority with a server-side reserve, prompt-cache affinity,
  `llm-router/README.md`). It is model-agnostic and reads only `/health` and `/slots`, which fwe serves
  with the same three fields (`routes.rs:136-150`).
- **Its backend list becomes operator output.** Two small llm-router PRs: a second config file or a
  `backends_file:` key the router reads next to its static config, so the operator-owned ConfigMap is
  separate from the Git one; and either SIGHUP reload or the documented statement that a restart is
  the reload (then the operator's hash annotation is the mechanism). Both are 0.5 h Go PRs with tests
  in `internal/config`.
- **It does not become an Endpoint Picker.** The Gateway API Inference Extension's `InferencePool`
  (v1, GA per the project's API reference, https://gateway-api-inference-extension.sigs.k8s.io/reference/spec/)
  with an EPP would do what llm-router does in the Gateway data plane, and Traefik would need to
  implement the EPP protocol (the implementer's guide, https://gateway-api-inference-extension.sigs.k8s.io/guides/implementers/).
  Two backends on different quantisations with a per-key reserve is not the EPP's model (it picks
  among identical replicas by KV state and load); llm-router's size-fit and 413 are also not there.
  Revisit only if the cluster moves to a Gateway API data plane with EPP support; today it runs
  Traefik v3.7 IngressRoutes (`failover.yaml:9-10, 30`, Traefik chart bump PR #248).
- **The Traefik failover (`failover.yaml`) becomes redundant** once every public route points at
  llm-router (PR #277 did that for the GH200 routes; `router.yaml:1-2`). The operator should not
  manage Traefik objects; a follow-up argo-things PR removes the `TraefikService` when the last route
  moves.
- **Metrics join up.** llm-router's `/metrics` on the admin port (`README.md` "Admin port") plus the
  operator's (section 10) plus fwe's SV16 `/metrics` give the soak gate its numbers: no 5xx on the new
  backend, no restarts, backend `up` for `soakHours`.

## 9. Prior art: borrow and leave

Checked 2026-12-19 by web search; the home cluster is five unique boxes with one copy of each model on
local NVMe, so most of this prior art solves a different problem (many identical replicas, shared
fast storage, a fleet of the same GPU).

| Project | What it is (source) | Borrow | Leave |
|---|---|---|---|
| **llm-d** (CNCF sandbox since March 2026, v0.7 May 2026 with predicted-latency scheduling GA, hierarchical KV offloading, scale-to-zero; https://github.com/llm-d/llm-d, https://www.cncf.io/blog/2026/03/24/welcome-llm-d-to-the-cncf-evolving-kubernetes-into-sota-ai-infrastructure/) | the **scheduler as a separate component that reads server state** (their EPP reads KV-cache status across replicas; llm-router reads `/slots`); "well-lit paths" as documented, tested configurations, which is what the plan's canary tables are | prefill/decode disaggregation over NIXL (one GPU per box here and the KV would cross a 10 GbE link; the plan's own numbers say link cost kills it, `project_inference_platform_core.md` "Physics"); vLLM as the engine; Helm/kustomize "guides" in place of an operator |
| **KServe `LLMInferenceService`** (production-ready CRD since v0.17, March 2026; v0.18 adds LWS-based multi-node autoscaling; API moving v1alpha1 to v1alpha2; https://kserve.github.io/website/blog/kserve-0.17-release, https://kserve.github.io/website/blog/kserve-0.18-release, https://kserve.github.io/website/docs/model-serving/generative-inference/llmisvc/llmisvc-overview) | the split between a **model spec** (where the weights are, as a URI) and a **serving spec** (replicas, router, scheduler); `spec.router` pointing at Gateway API | a whole platform (Knative/Istio lineage, autoscaling, PSS-restricted templates that would forbid `IPC_LOCK` and hostPath, `v0.18` notes); a conversion webhook treadmill between API versions |
| **NVIDIA Dynamo** (operator with `DynamoGraphDeployment`, `DynamoGraphDeploymentRequest` as an SLA-driven front door, `DynamoCheckpoint` for warm restore, v1beta1 as the supported surface, scaling moved to a `ScalingAdapter` + HPA/KEDA/Planner; https://docs.nvidia.com/dynamo/dev/reference/api/kubernetes/full-api-reference) | **`DynamoCheckpoint`**: a CR for a warm-restore artifact is exactly fwe's `.k3sn` snapshot and the SV18 snapshot-on-stop; make the snapshot a status field with digest and age, and make "restore re-reads bytes at startup; health alone does not prove residency" (`glm53-gh200/llama-server.yaml:9`) a condition | the graph-of-components model, NATS/etcd planes, the Planner; Dynamo's Intel path needs the Intel DRA driver which is beta (below) |
| **Kubernetes DRA** (GA in 1.34, kubernetes.io blog 2025-09-01; 1.36 added device metadata to containers, 1.37 made DRA extended resources GA per the kubernetes.io 2026 posts; NVIDIA donated its GPU DRA driver to CNCF at KubeCon EU March 2026; AMD published a GPU DRA driver in January 2026 for partitions; Intel's `intel-resource-drivers-for-kubernetes` is labelled beta / non-production on pkg.go.dev) | nothing **now**: all three vendors' device plugins already work on this cluster and the operator pins by node; later, a `DeviceClass` per vendor and the device attributes (memory size) would replace the sysfs probe for the `FweNode` status | switching the cluster's GPU plumbing while fwe is being ported; the Intel path is the one Haley needs most (two NUCs) and is the least mature |
| **Gateway API Inference Extension** (`InferencePool` v1 GA; EPP optional at the API level in future; https://gateway-api-inference-extension.sigs.k8s.io/api-types/inferencepool/) | the vocabulary: a pool of endpoints with a picker; `X-LLM-Router-Backend` headers already mirror what EPP implementations log | adopting it (section 8) |

One borrowed principle over all of them: **status over spec**. Every one of these operators keeps
observed facts (ready replicas, KV index, checkpoint age) in `status` and never edits the user's spec.
The one spec field a window touches here, `phase`, is deliberately the only exception.

## 10. Prometheus metrics

Operator (`/metrics` on an admin port, `ServiceMonitor` in argo-things like gotify-mcp has a
blackbox probe, `configs/gotify-mcp/networkpolicy.yaml` comments):

- `fwe_model_verified{model,node}` 0/1; `fwe_model_verify_seconds{model,node}`;
  `fwe_model_file_age_seconds{model,node,file}` (mtime drift catches a silent re-copy).
- `fwe_serving_phase{serving,backend,phase}` one-hot; `fwe_serving_canary_result{serving,backend}` 1
  pass, 0 fail, -1 not run; `fwe_serving_canary_digests_checked`; `fwe_serving_in_router`;
  `fwe_serving_soak_remaining_seconds`.
- `fwe_placement_coverage{placement,target}` for `bank`, each box, `nvme`, `nvme_if_box_down`;
  `fwe_placement_set_bytes{placement,box}`; `fwe_placement_served_matches_plan{placement,box}`.
- `fwe_node_memory_bytes{node,kind}` for `system`, `vram`, `gtt`; `fwe_node_bandwidth_gbps{node,device}`;
  `fwe_node_page_size_bytes{node}`.
- Standard controller metrics: `fwe_reconcile_total{controller,result}`, `fwe_reconcile_seconds`,
  `fwe_reconcile_errors_total`.

From the engines, not the operator: fwe SV16 `/metrics` with the fork's metric names so `bench.py`
and the existing dashboards keep working (`plan §5 SV16`); llm-router's `/metrics` on 9090
(`router.yaml:37-38, 235`). Alert rules belong with the existing ones in
`argo-things/configs/monitoring-extras/custom-rules.yaml`: canary failed, backend left the router,
served set differs from plan, model file mtime changed while `Serving`.

## 11. PR list

Repo `xerootg/fwe-operator`, public. Hours use the plan's calibration (`plan §1.2`: math port with a
reference 0.5 to 1.5 h; server feature 1 h to write but two to three PRs; one fix PR per two feature
PRs). Gates are `cargo test` assertions or a cluster check named in the row. None of these needs a
production box; the two marked "rides" happen inside SV20's and SV21's windows, which exist anyway.

| # | Id | PR | Gate | h | Needs |
|---|---|---|---|---|---|
| 1 | OP1 | Workspace: `fwe-place`, `fwe-operator-api`, `fwe-operator`; `kube` 5.2 / `k8s-openapi` 0.29 / `schemars` 1 pinned; five gates in CI; LICENSE per Haley's answer (§12); README with the Git-owns-intent rule | CI green on amd64 and arm64; `crdgen` output committed and asserted equal | 1.0 | nothing |
| 2 | OP2 | `fwe-place`: port of `f53place.py` plan, bank model, overlap tail, assignment, coverage; `fwe-core` slot arithmetic called, not copied | `plan.json` byte-equal to the Python on `test_f53place.py`'s synthetic GGUF and K3XS models (the Python test models are regenerated into committed fixtures); the 78,000 MiB UD-Q2_K_XL slot counts 8,912 / 421 / 204 reproduced (`README.md:431-433`) | 1.5 | fwe ES2 (`expert_bank.rs`, not merged as of fwe main `da59cc9`; until then the port carries its own slot arithmetic with a test against the fork's logged counts, and switches to `fwe-core`'s when ES2 lands) |
| 3 | OP3 | `FweModel` CRD + controller: verify Job template, per-file sha256 with size/mtime memo, `inspect-gguf` and `verify-store` result parsing, `Verified` condition | golden-file Job template; controller test with the mock client: a changed mtime triggers one Job, an unchanged one triggers none; one Job per node at a time | 1.5 | fwe `inspect-gguf`, `verify-store` (exist) |
| 4 | OP4 | `FweNode`: NFD label snapshot, sysfs probe DaemonSet or Job image, `Probed` condition; fwe PR `fwe probe-node` printing `DeviceCapabilities` JSON (0.5 h of the 1.5, in fwe-engine) | probe output parsed from fixtures for amdgpu (vram + gtt), xe (no local memory), nvidia; run once on the gpu node (experimental box, `project_gpu_node_4060ti.md` "Owner, 2026-12-17") and the laptop | 1.5 | nothing |
| 5 | OP5 | `FweExpertPlacement` controller: CSV ConfigMap in, set ConfigMaps out, coverage status, advertised-set comparison | set ConfigMap bytes equal `fwe-place` output; a changed budget republishes exactly the boxes whose sets changed | 1.0 | OP2, OP3 |
| 6 | OP6 | `FweServing` CRD + Deployment template: Recreate, grace, SIGINT preStop, `ulimit -c 0`, `IPC_LOCK`, hostPath roots, slots/bank flags, per-`compute.kind` device resource and runtime class; `render` subcommand | golden files for cuda/sm_121, cuda/sm_90, level-zero, hip, cpu; every fork manifest line from `plan §5 "Manifest lines no step above covers"` is either emitted or listed as dropped in the PR | 1.5 | fwe SV18 (snapshot on SIGINT) for the preStop to be honest |
| 7 | OP7 | `FweServing` state machine: Parked / Loading / Canarying / Soaking / Serving / Failed; canary Job running the SV19 image; status table | mock-client test walks the machine with a passing and a failing canary; a failing canary never writes the router ConfigMap | 1.5 | fwe SV19 |
| 8 | OP8 | Router integration: operator-owned backends ConfigMap, hash annotation rollout; llm-router PRs `backends_file` + reload semantics (0.5 h, Go, in llm-router) | llm-router test: static + backends file merge; operator test: `Pass` adds the backend last with `reserve_slots`, `Serving` reorders | 1.5 | OP7 |
| 9 | OP9 | Metrics, `/healthz`, `/readyz`, ServiceMonitor and alert rules (the rules PR is in argo-things) | metric names in a test; `promtool check rules` on the rules | 0.75 | OP7 |
| 10 | OP10 | argo-things: CRDs app in a low wave, Lua health, `ignoreDifferences` on `/spec/phase` and the router backends; the kimi-k3 CRs for glm-flash at `phase: Parked`; CI vendors the CRD schemas for kubeconform | render diff clean; kubeconform passes on the CRs; operator Healthy in Argo with nothing to do | 1.0 | OP1-OP9 |
| 11 | OP11 | First box through the operator: `phase: Canary` on the box SV20 chooses; canary Pass; soak; rollback drill by `phase: Parked` | **rides SV20's window**: identical digests to the hand-run canary; rollback under ten minutes measured | 0.75 | SV20 |
| 12 | OP12 | Second box, cutover: `phase: Serving` on both, fork Deployments stay at zero for rollback | **rides SV21's window** | 0.5 | SV21 |
| 13 | OP13 | Expert boxes under the operator: nuc1/nuc2 `FweExpertPlacement` with measured budgets from `FweNode`, box pods from fwe ER3 `fwe expert-serve` | advertised sets match the plan; coverage status equals `f53place coverage` on the same CSV | 1.0 | fwe ER1-ER3 (plan "Later", decision 7); not before |

Planned: 13 PRs, about 16 h. Expect about 6 fix PRs, about 6 h. No production windows of its own.

**Order relative to the GLM milestones** (`plan §4`):

- During **M0/M1** (now): nothing in this list is required and nothing here may touch the GH200 or the
  Spark. OP1, OP2, OP4 can be written by a second agent on the laptop and the gpu node without
  interfering with the M1 agent; they also give the EVO-X5 a `FweNode` the day it joins.
- During **M2/M3** (GPU exactness and speed, Spark and GH200 windows): OP3, OP5, OP6 in CI only. The
  windows are the scarce resource (`plan §Short version`), and an operator canary that is not yet
  identical to the hand canary would only cost window minutes.
- **M4** (multi-slot): OP7 after SV18/SV19 exist.
- **M5** (API parity and canary): OP8-OP11. OP11 *is* SV20 run through the operator; if OP7-OP10 are
  not merged by then, SV20 runs by hand as planned and OP11 slips to a later window. The operator is
  not on the critical path.
- **M6**: OP12 with SV21.
- **Later**: OP13 with the remote tier, and the DRA revisit (§9) when Intel's driver leaves beta.

## 12. Decisions for Haley

1. **Licence.** llm-router and dash-operator are AGPL-3.0 (`llm-router/LICENSE:1`;
   `project_evo_x5_pro.md` "public AGPL-3.0 github.com/xerootg/dash-operator"); fwe-engine is
   GPL-3.0 (`fwe/LICENSE:1`). The operator is a network service and would link `fwe-core` /
   `fwe-formats`. GPL-3.0 code may be combined into an AGPL-3.0 program (GPLv3 §13 permits it), so
   **AGPL-3.0 for fwe-operator works with fwe-engine as is**; GPL-3.0 would match the engine and makes
   no practical difference for a single-user service. Recommendation: AGPL-3.0, consistent with the
   other two services. Say which.
2. **API group domain** for the CRDs (`fwe.<domain>`): a domain she owns that is not the private one.
3. **`autoPromote`** default: operator promotes `Soaking` to `Serving` after the timer (my default),
   or waits for a Git PR.
4. **Rust confirmed** (section 7), or Go to sit next to llm-router.
5. **The 4060 Ti memory size** (8 or 16 GB) and whether the gpu node is an allowed first target for
   OP4's probe and OP6's templates (memory says it is the next gym, `project_gpu_node_4060ti.md`).
6. **Intel path privileges**: accept `privileged: true` + `/dev/dri` hostPath for the Level Zero
   backend as the K3 worker did, or make the Intel plugin's device injection sufficient a requirement
   (unverified today).

## 13. Unverified items, collected

- The 4060 Ti's VRAM (8 versus 16 GB).
- Whether the pinned NFD chart tag has arm64 images (needed to label the Spark and GH200 without the probe).
- What Level Zero reports as device memory on Arrow Lake-H under i915 versus xe on kernel 6.8, and
  whether the Intel plugin's cgroup device allow is enough without `privileged`.
- Whether llm-router reloads its config on a signal (README shows only `-config` at start).
- The Argo CD custom-health configuration key for the pinned Argo chart.
- Intel DRA driver maturity beyond "beta / non-production" on pkg.go.dev.
- The exact `kube` / `k8s-openapi` / `schemars` triple: docs.rs `kube/5.2.0` says 5.2.0 / 0.29.0 /
  schemars 1 with Rust 1.95; confirm on crates.io before pinning.

## Sources (web)

- llm-d: https://github.com/llm-d/llm-d ; https://www.cncf.io/blog/2026/03/24/welcome-llm-d-to-the-cncf-evolving-kubernetes-into-sota-ai-infrastructure/ ; https://aws.amazon.com/blogs/machine-learning/introducing-disaggregated-inference-on-aws-powered-by-llm-d
- KServe: https://kserve.github.io/website/blog/kserve-0.17-release ; https://kserve.github.io/website/blog/kserve-0.18-release ; https://kserve.github.io/website/docs/model-serving/generative-inference/llmisvc/llmisvc-overview ; https://developers.redhat.com/articles/2026/04/21/kserve-llm-d-optimized-gen-ai-inference
- NVIDIA Dynamo: https://docs.nvidia.com/dynamo/dev/reference/api/kubernetes/full-api-reference ; https://docs.nvidia.com/dynamo/latest/kubernetes/model-deployment/deploy-on-intel-gp-us
- DRA: https://kubernetes.io/blog/2025/09/01/kubernetes-v1-34-dra-updates/ ; https://kubernetes.io/blog/2026/05/07/kubernetes-v1-36-dra-136-updates/ ; https://kubernetes.io/blog/2026/09/03/kubernetes-v1-37-dra-updates/ ; https://blogs.nvidia.com/blog/nvidia-at-kubecon-2026 ; https://rocm.blogs.amd.com/software-tools-optimization/dra-gpu/README.html ; https://beta.pkg.go.dev/github.com/intel/intel-resource-drivers-for-kubernetes ; https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/26.7/dra-intro-install.html
- Gateway API Inference Extension: https://gateway-api-inference-extension.sigs.k8s.io/reference/spec/ ; https://gateway-api-inference-extension.sigs.k8s.io/guides/implementers/ ; https://gateway-api-inference-extension.sigs.k8s.io/api-types/inferencepool/
- kube-rs: https://docs.rs/crate/kube/5.2.0
- amdgpu sysfs and Strix Halo memory: https://docs.kernel.org/gpu/amdgpu/driver-misc.html ; https://rocm.docs.amd.com/en/latest/how-to/system-optimization/strixhalo.html ; https://github.com/ggml-org/llama.cpp/issues/18159
