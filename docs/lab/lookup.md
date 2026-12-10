# Lab: doing less via repeated text (n-gram / lookup drafting)

Question: code authoring repeats a lot of text (identifiers, edited copies of a pasted file, tool-call arguments).
Speculative decoding with an n-gram "draft" copied from the context costs no extra model. How much does it buy on
this box, for which kinds of prompts, why, and what would it buy if the target model could verify K tokens for the
price of one (weights read once, K activation vectors), which is what an FPGA weight engine can do?

Code and raw data: `docs/lab/data/lookup/`. Everything is measured unless marked *model* (computed from measured
parts) or *estimate*.

## Short answer

1. **Lookup drafting is a big, free win for exactly one kind of output: reprinting text that is already in the
   context.** Editing a pasted 214-line file and printing it back went from 3.9–4.1 tok/s to 14.9–15.3 tok/s with
   the fork's default `--spec-type ngram-simple` (7.6–7.8 tokens per target pass), and to 16.6–16.9 tok/s with
   `GGML_OP_OFFLOAD_MIN_BATCH=12`. Output was token-identical to plain decoding.
2. **For everything else it does nothing or hurts.** New code, boilerplate, tests, prose and agent tool calls
   rarely repeat 6–12 tokens of earlier text, so the default drafters mostly stay silent; shorter keys fire on accidental
   matches and are slower than plain decoding. Even a perfect-confidence lookup drafter gets at most 1.03–1.36
   tokens per pass on those prompts: the next tokens are simply not in the context. A corpus prior (1.75 M tokens
   of Python) adds ≤ 6%.
3. **Best config found for this box** (paired run, same hour): `GGML_OP_OFFLOAD_MIN_BATCH=8` with `--spec-type
   ngram-simple,draft-mtp --spec-ngram-simple-size-n 6 --spec-draft-n-max 2`. Edits that reprint the file:
   **21.4–23.6 tok/s vs 4.06 plain (5.3–5.8x)**; boilerplate 1.25x, new code 1.16x, tests and tool calls
   1.08–1.09x, prose 0.97x. n-gram copies, MTP fills the gaps.
   **Corrected (round 1):** those runs stopped at 512 tokens, inside the first 28% of the file, before any
   edit site. Run to the end of the file (3 alternating repeats each, idle box), the same config gives
   **4.53x decode / 4.18x wall on B_edit and 3.12x / 2.96x on B_doc**, not 5.3–5.8x. See "Round 1" below.
4. **Round 1 update:** decode-once CPU kernels for IQ4_XS, IQ3_XXS and IQ3_S (bit-identical results) make MTP
   **1.75–2.1x** on code and tool calls (from 1.16–1.26x stock on an idle box). See "Round 1: the decode-once
   kernel" and the IQ3 section after it.
   **The reason the gains are not larger is the cost of verifying K tokens, not the drafts.** On this box a pass
   over 2 tokens costs 1.45 plain steps and 3 tokens 2–2.4, because the CPU's share of the weights is compute-bound
   per extra token (profiled: the CPU matmuls are all of the growth, at ~0.3 T int8 MAC/s even in their best
   regime). That is also why MTP (85–100% acceptance on code) is a wash here (±10%, +18% on tool calls).
   Copies only win because 49-token passes are cheap in a different way: ggml streams the CPU's weights to the GPU
   over PCIe for big batches (a flat ~1.2 s per pass, whatever K). Disabling that halves the copy speed.
5. **If verification read the weights once for K tokens (the FPGA weight engine's natural mode), the picture
   changes completely** (*model*): MTP becomes ~2.3x on all prompts, edits ~20x, and n-gram + MTP chain
   cleanly (n-gram for copies, MTP for new text). If ~8% of a plain step of non-weight work still scales with each
   extra token, edits drop to ~7x and the rest stay at ~2x: that per-token work is the next bottleneck (8% is a
   pessimistic bound; the CPU-side part measured ~1.3% per extra token).
6. **For the FPGA design:** support K activation vectors per weight pass (8–16 lanes), and plan the CPU side too:
   the CPU kernel's per-column cost, not the FPGA, sets the system's T(K) as long as the CPU holds most rows.
7. **Two things to fix in the fork, found on the way:** `ngram-cache` keeps its state across requests (`begin()`
   is a no-op), so it indexes each new prompt only from the previous request's length on and drafts stale
   statistics: measured 0.53–0.83x of plain, reproduced exactly offline. And `GGML_OP_OFFLOAD_MIN_BATCH` (default
   32) decides half the copy speed: 12 is ~10% faster here, "never" is 2x slower.

## Round 1 (2026-12-09) in short

A review of this notebook raised ten points; each was measured again. What changed, in order of consequence:

1. **The flat-verifier ceiling (~20x on edits) was sized at a 1k context.** At 32k each extra verify token costs
   ~240 ms of CPU attention (more than a plain step at 1k); with flat weights but per-query attention the edit
   ceiling falls to ~1.25x and MTP to ~1.4x. The K-lane design needs K-query attention (KV read once per pass), or
   attention on the GPU, where measured T(K) at 8k is flat (226 ms → 871 ms at K = 16, as at 1k).
2. **The K = 8–16 plateau is a different kernel**, ggml's tiled k-quant matmul, which always computes 16 columns.
   The jump past 16 is its wide path. The threshold of 8 is ~right (crossover K ≈ 6–7).
3. **Decode-once CPU kernels (bit-identical to stock) make MTP ~1.75–2.1x on code and tool calls** on this
   box (stock MTP 1.16–1.26x idle). IQ4_XS alone gave 1.35–1.46x; the profile then showed the UD mix's IQ3_S /
   IQ3_XXS tensors cost 4.5x / 3.3x IQ4_XS per byte per column, and doing the same for them took T(3) from 2.3x
   to 1.5x a plain step. Biggest software win of the round.
4. **Full-length reprints: 4.53x decode / 4.18x wall on B_edit, 3.12x / 2.98x on B_doc**, not 5.3–5.8x;
   B_doc's output differs from plain at token 802 (an MTP near-tie).
5. **Agent sessions with a cached prefix: MTP 1.18x end to end**, prefill included; MTP adds ~8.5% to cold
   prefill (its head's catch-up pass over every prompt token). Short tool results prefill at only ~10–15 tok/s.
6. **Restores are long-tail rejections**; covering them with recurrent snapshots would need ~7 GB and cost more
   per long pass than it saves. A recurrence-only replay (keep per-token DeltaNet inputs) is the design that would.
7. `LLAMA_SPEC_EXACT` does nothing for qwen35 (only glm5-next reads `exact_verify`); 4.7 tok/s baseline not
   reproduced (4.45 at depth 0).

## Round 1 (2026-12-09): full-length reprints, paired and repeated

The 512-token numbers above covered only the copy-heavy top of `jobqueue.py`. The reprint is 1797 tokens (B_edit)
and ~1960 (B_doc), and the edits (the `INSERT` and `ORDER BY` changes, the docstrings further down) all come after
token 512. Same two configs as below, `n_predict 2400` (every run stopped at EOS), plain and best alternating, three
times, one lock hold, idle box (load = the server itself). `results.csv` rows `p6_*`, `passes.csv`, `loads/p6_*`.

| prompt | plain tok/s (3 runs) | best tok/s (3 runs) | decode ratio | plain wall | best wall | wall ratio | tok/pass | restores |
|---|---|---|---|---|---|---|---|---|
| B_edit (1797 tok) | 3.99 (3.93–4.01) | 18.06 (18.03–18.08) | **4.53x** (4.50–4.60) | 459.9 s | 110.1 s | **4.18x** | 18.2 | 23 |
| B_doc (~1960 tok) | 3.97 (3.96–4.01) | 12.38 (12.37–12.38) | **3.12x** (3.08–3.13) | 502.6 s | 168.9 s | **2.98x** | 10.4 | 37 |

- **Repeats agree to <2%** on an idle box. The 4.41x decode / 4.07x wall from the reviewer's single pair is
  inside this range once its plain run (4.065) is taken as the fast end.
- **Why the full file is slower than the first 512 tokens.** The top of the file is pure copy (20.5 tok/pass);
  further down every edit site breaks the copy, the 6-token key needs 6 fresh tokens to re-lock, and each partly
  rejected long draft costs a checkpoint restore plus a replay. B_edit: 98 passes, 23 restores (67% of drafted
  tokens accepted). B_doc writes a new docstring for every function, which is new text: 37 restores, 58% of drafted
  tokens accepted, 10.4 tok/pass.
- **Wall time includes ~10.5 s of prefill** that drafting does not help (and that the MTP config makes ~8% slower,
  see "Prefill" below), so the end-to-end ratio sits 0.1–0.35 below the decode ratio.
- **Output identity, full length:** B_edit is identical to plain (md5 `60fb73e461ac`, all six runs). **B_doc is
  not**: at token 802 the best config writes "return the count of affected rows" where plain writes "return the
  count" (1960 vs 1956 tokens). The same MTP near-tie flip as on A_new and D_prose; the 512-token window ended
  before it. So "identical on the reprint prompts" held for one of two at full length.
- **Restores are almost all long tails.** Restores happen exactly when the rejected tail is longer than 2 (the
  snapshot depth, see Round 1 / snapshots). In these runs 35 of 37 (B_doc) and 23 of 23 (B_edit) restores had a
  rejected tail of 9 tokens or more, 50 of 60 were ≥ 24.

### Round 1: snapshots, restores, and why raising `need_n_rs_seq` does not pay as is

From `steps.csv.gz` (`restores_by_tail.csv`): in every chain run a step restores a checkpoint **exactly when the
rejected tail is longer than 2**, never at 1–2. final_best: 662 fully accepted steps, 170 with a 1–2 token
rejected tail (0 restores), 32 with a longer tail (32 restores; 23 of them ≥ 24 tokens). Without a model drafter
in the list (ngram-cache) every rejection restores, even a 1-token one.

The obvious patch, `need_n_rs_seq = max(draft.n_max, n-gram draft length)`, was **not built**, because the source
shows what it would cost:

- `n_rs_seq` is the number of extra copies of the whole recurrent state kept per sequence. The server log gives
  the state: 432 MiB S + 17 MiB R for 1 + 2 planes, i.e. **~150 MiB per snapshot** (48 DeltaNet layers, f32).
  Covering a 48-token draft needs 48 snapshots: **~7 GB more**, two thirds in RAM and one third (~2.3 GB) in VRAM
  next to `-ngl 18`. It does not fit the 6 GB card with this layout.
- `build_recurrent_attn` (`src/models/delta-net-base.cpp`) has `ggml_gated_delta_net` write
  min(n_tokens, n_rs_seq + 1) states per pass into its output and then copies them into the cache. A 49-token
  pass would write ~7 GB twice: **~0.2–0.35 s per long pass** at this box's memory bandwidth, on passes that take
  ~1.2 s. Short MTP passes (3 tokens) would be unchanged.
- What it saves: one replay per restore. B_edit full length: 23 restores x ~0.3–0.5 s ≈ 7–11 s out of 99 s.
  What it costs: ~70 long passes x 0.2–0.35 s ≈ 14–25 s. **Predicted net loss**, plus memory that is not there.
  Intermediate depths (8, 16) save almost nothing: 50 of 60 full-length restores have tails ≥ 24.

**What would make rollback cheap (design note, not tried):** a DeltaNet state after token t is a function of the
state before the pass and the per-token inputs (q, k, v, gate, beta) of tokens 1..t, and that recurrence reads no
weights. Keeping those inputs for the pass (a few MB per token for 48 layers, versus 150 MiB per full snapshot)
and, on partial accept, re-running only the recurrence from the pass-start state (`GATED_DELTA_NET` costs ~2 ms
for one token at K = 1 in the profile) would replace the full-model replay (a 1–4 token pass, 0.25–0.7 s) with
a few milliseconds, at no snapshot memory. The short conv state is the last 3 inputs and is free to rebuild. That
removes the restore cost from long-draft speculation entirely; worth ~7–10% on full-length reprints here, and more
for drafters with lower acceptance. The same applies to an FPGA K-lane verifier: it keeps the per-lane recurrent
inputs, not K state copies.

### Round 1: agent sessions with a cached prefix, and what MTP does to prefill

`agent_session.py` (driven by `sess.sh`, `holdS.sh`): the E_tool prompt (2216 tokens: system prompt, three tool
schemas, a `read_file` result with the whole file), then a 6-turn tool-use session with `cache_prompt: true`. The
tool results are canned and depend only on the tool name (`edit_file` → "OK", `run_shell` → a fixed pytest
failure, `read_file` → the file), so a config's transcript is deterministic. The script now also checks each call
(strict JSON object with a name and arguments, closed by its tag), answers a malformed one with an error result, and
records the outcome in a `call` column. The runs below predate that check; `agent.csv` keeps only an md5 of each
turn's text, so the archive cannot show whether any call was malformed. Before the session, three cold
prefill probes of the same 2216 tokens (`cache_prompt: false`, `n_predict 1`). Four configs, two repeats each,
interleaved, one lock hold, idle box (`agent.csv`).

| config | cold prefill, 2216 tok | session wall (6 turns) | per-turn new prompt | its prefill time | transcript |
|---|---|---|---|---|---|
| plain | 11.78 s | 170.5–170.7 s | 26–65 tok | 2.7–2.8 s (1.9 s for 65) | A |
| `MIN_BATCH=8` | 11.78 s | 160.9–161.3 s | 28–65 tok | 1.8–1.9 s | B |
| MTP n2 | **12.78 s (+8.5%)** | 145.0–145.2 s | 26–64 tok | 2.7–2.8 s | A (identical to plain) |
| best (ngram-simple 6 + MTP n2, `MIN_BATCH=8`) | 12.75 s | 134.4–134.7 s | 26–64 tok | 1.9–2.0 s | B (identical to MIN_BATCH=8) |

- **In a cached session MTP is 1.18x end to end** (plain 170.6 s → MTP 145.1 s, same transcript, prefill
  included), and the best config 1.20x against its own baseline (161.1 → 134.5 s). The cold-turn regression the
  review found is real but only for the first turn: MTP's prefill costs ~1 s more per 2.2k new prompt tokens,
  which a cached session pays once.
- **Why MTP slows prefill:** with `draft-mtp` the speculative state's `process()` hook runs on every prefill
  ubatch: the target has to output its hidden state for every prompt position, and the MTP head does a catch-up
  decode over all of them (its own KV cache needs every position). That is ~0.45 ms per prompt token here,
  ~8.5%. `GGML_OP_OFFLOAD_MIN_BATCH=8` costs nothing on cold prefill (big ubatches go to the GPU either way).
- **The small prefills between turns are in T(K)'s bad zone.** A 28-token tool result takes **2.7–2.8 s** to
  prefill with the default offload threshold (28 < 32: the CPU's tiled-wide path), 1.8–1.9 s with the threshold
  at 8 (PCIe), and 65 tokens take 1.9 s either way. That is ~10–15 tokens/s of prefill for short tool results,
  about as long as writing 8–12 tokens. `MIN_BATCH=8` alone is 1.06x end to end on this session for that reason.
- **The offload threshold changes the transcript.** plain and `MIN_BATCH=8` diverge in turn 0 (86 vs 93 tokens
  of preamble), then both make the same calls; MTP does not change either transcript. Batch-dependent numerics
  again: which device and kernel prefill a span decides near-ties later.
- Prefill is 7–9% of this session's wall time with cached prefixes (6 turns, ~12 s of ~145–170 s). Decode
  dominates once the prefix is cached, which is where drafting helps.

### Round 1: which kernel runs at which K

Read from the source, then measured. `ggml_compute_forward_mul_mat` (ggml-cpu.c) tries, in order: the Hadamard
hint, the **tiled k-quant matmul** (`ggml-cpu/tiled/tiled.cpp`, upstream "tiled mul_mat for k-quants"), the
fork's env-gated g53c experiment, llamafile's sgemm (no IQ4_XS support), then the generic 16 x 16 `vec_dot` loop.

- The tiled kernel takes IQ4_XS **only when the batch has at least 8 columns** (`ggml_tiled_min_batch`:
  `rows >= 8`; `GGML_CPU_TILED_MM_FORCE=1` forces it for every K, `GGML_CPU_TILED_MM=0` turns it off). It unpacks
  a weight tile once into a workspace (codes as `value + 128`, scales as int32) and reuses it for every column.
- Its AVX2 micro-kernel (`tiled_run_microtile_avx2`) **always computes 16 columns** (`TILED_MICRO`, two groups of
  8), padding when K < 16. Past 16 columns a "wide" path takes over (256-row tiles).
- Below 8 columns IQ4_XS runs `vec_dot_iq4_xs_q8_K` once per (row, column): every column redoes the nibble
  lookup and the dot, so cost is linear in K.

T(K) at depth 1024, CPU matmuls only (`GGML_OP_OFFLOAD_MIN_BATCH=100000`), `pp_dispatch.csv`, ms:

| K | 1 | 2 | 3 | 4 | 6 | 7 | 8 | 12 | 16 | 17 | 24 | 32 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| tiled off (vec_dot for all K) | 227 | 382 | 528 | 682 | 992 | 1148 | 1335 | 1960 | 2557 | 2706 | 3800 | 5003 |
| tiled forced for all K | 937 | 955 | 950 | 974 | 1008 | 1010 | 1024 | 1046 | 1060 | 1751 | 1832 | 1904 |
| default (first sweep, see note) | 225 | 377 | 528 | 871 | 1372 | 1594 | 1604 | 1653 | 1684 | 2878 | 2169 | 3000 |

(The "default" sweep ran first and is 30–60% above both others from K = 4 on, including K = 4–7 where it runs the
same vec_dot code as "off"; something else loaded the box for those two minutes.) **Repeat, three configs
interleaved twice** (`pp_dispatch2.csv`, ms): default K = 1/2/4/6/7: 226/380/696/996/1146, K = 8/16/24:
997–1012/1075–1080/1814–1853; forced 920–923 at K = 1, 993–1022 at 6–7, 1063–1119 at 16; off 1303–1336 at 8, 2549–2556
at 16. **default = off below 8, = forced from 8**, exactly as the source says. The crossover is at K ≈ 6 (996 vs
993–1000); at K = 7 forcing the tiled kernel saves 11% (1146 → 1015–1022).

Per weight type (`GGML_CPU_NODE_PROFILE`, thread-0 wall ms per pass at depth 0, `profsplit.csv`, from
`prof_r1_*.tsv.gz`; "unnamed" are matmuls the graph does not name, mostly the DeltaNet input projections):

| path, K | IQ4_XS (5.1 GB) | IQ3_S (1.1 GB) | IQ3_XXS (0.6 GB) | Q4_K (0.8 GB) | IQ2_S/XS | unnamed | non-matmul |
|---|---|---|---|---|---|---|---|
| vec_dot, 1 | 75 | 36 | 14 | 10 | 5 | 18 | 22 |
| vec_dot, 4 | 188 | 143 | 56 | 18 | 18 | 48 | 29 |
| vec_dot, 16 | 948 | 744 | 299 | 75 | 94 | 227 | 68 |
| tiled, 1 | 446 | 143 | 80 | 48 | 30 | 89 | 30 |
| tiled, 16 | 473 | 158 | 85 | 53 | 35 | 94 | 59 |

- **Per extra column, per GB of weights, IQ3_S costs 4.5x and IQ3_XXS 3.3x what IQ4_XS costs** in the vec_dot
  path (33 and 24 vs 7.3 ms per GB per column, K 1→4). The UD mix puts 20% of the CPU bytes in those two types
  and they take ~45% of the per-column matmul time. Their vec_dots gather grid entries with scalar loads for
  every column.
- **The tiled kernel at one column is 6x slower than vec_dot on IQ4_XS** (446 vs 75 ms): its unpack into the
  workspace, and the 16 padded columns, are a fixed cost that only pays from ~6 columns.

### Round 1: `LLAMA_SPEC_EXACT` on this model

`LLAMA_SPEC_EXACT=1 LLAMA_PREFILL_ISOLATE=1` with MTP n2 on the two prompts where MTP flips near-ties (A_new,
D_prose; `results.csv` rows `x_*`, same lock hold): **output identical to non-exact MTP, not to plain decoding**
(A_new `c54df49042ff` both, plain `a463d32931e5`; D_prose `eac73a46a95f` both, plain `436d117d9ca8`). Speed
unchanged (4.85 vs 4.87, 4.01 vs 4.03 tok/s). The reason is in the source: the server side of the mode (one
sample and accept per emitted token) is model-independent, but the numerics side, `cparams.exact_verify`, is only
read by `src/models/glm5-next.cpp`. For qwen35 nothing computes the verify batch differently. And the flips do not
come from the CPU matmuls: for K < 8 they run the same per-column vec_dot as K = 1 (and the decode-once kernel is
bit-identical too). The candidates left are the multi-token kernels that differ from their single-token versions:
the chunked gated-delta-net (`GDN_CH` vs `GDN_AR` in `delta-net-base.cpp`), the CUDA matmuls of the 18 GPU layers
(batched vs vector kernels), and flash attention over K queries. An exact mode for qwen35 would run the verify
batch's recurrence autoregressively (cheap: `GATED_DELTA_NET` is ~2–20 ms per pass) and force the GPU's
single-column kernels; not tried.



What this says:

- **The plateau is the 16-column padding, not a cheap regime.** The tiled kernel costs ~940 ms at K = 1 and
  ~1060 ms at K = 16: **~8 ms per extra column, but a fixed ~4x of a plain step**, because it does the arithmetic
  for 16 columns whatever K is. vec_dot costs ~155 ms per extra column. They cross at K ≈ 6 (992 vs 1008), so
  upstream's threshold of 8 is close to right for this kernel; 6–7 would save ~10% on 7-token passes.
- **Padding 5–7-token drafts to 8 buys nothing:** the forced tiled kernel at K = 5–7 already costs what K = 8
  costs (1008–1024 ms). Lowering the threshold to 6 is the same effect without wasted draft slots.
- **The arithmetic rate in the tiled kernel is the real limit.** 16 columns x ~20 G MAC per column (the CPU
  share) in ~0.94 s is ~0.34 T MAC/s, the same ~0.3 T MAC/s the per-op profile showed. The micro-kernel uses
  AVX2 `sign / maddubs / madd` (no AVX-VNNI path on this CPU, which has AVX-VNNI but no AVX-512). The reviewer's
  "~9 ms per extra column" estimate is right about the marginal cost the tiled kernel already reaches, and wrong
  as a T(K): the fixed padded cost dominates.
- **So a K-exact version of the same kernel is the cheap fix to try:** compute only ceil(K/8) column groups (8 at
  a time is the kernel's natural group), so K = 2–8 costs one group. *Estimate* from the numbers above: the
  16-column pass is ~720 ms above vec_dot's K = 1, i.e. ~360 ms per 8-column group, so T(2..8) ≈ 225 +
  360 = ~590 ms against 382–1335 today: a win from K ≈ 4 on, a loss at K = 2–3 (MTP's sizes). The
  microbenchmark below asks the sharper question: how cheap can an extra column be.
- **Past 16 columns the wide path costs ~1.75 s flat** (17: 1751, 32: 1904), 1.65x the narrow path. That is the
  20–31 bump in the earlier sweeps (at 32+ the PCIe offload took over there). Extending the narrow path to 32
  columns, or offloading from K = 8 (the best config does), avoids it.

### Round 1: how cheap can an extra column be on this CPU (microbenchmark)

`data/lookup/kcol/kcol.c`: one ffn_up-sized IQ4_XS matrix (17408 x 5120, 47 MB, random codes) times K Q8_K
activation columns, 8 threads, 21 timed runs, medians (`kcol/kcol_box.out`, idle box, lock held). Three kernels,
all checked against a scalar reference (max relative error 1e-4):

- `per_column`: ggml's AVX2 `vec_dot_iq4_xs_q8_K` arithmetic, called once per column (what ggml does for K < 8).
- `decode_once`: the same arithmetic, but each 64-value piece of a weight row is decoded once (nibble LUT,
  sign) and then dotted into all K columns (`sign / maddubs / madd` per column).
- `once_vnni16`: decode once into int16 with the sub-block scale folded in, activations widened to int16,
  four AVX-VNNI `vpdpwssd` per 64 values per column.

ms per matrix (unpinned, two repeats; pinned to one thread per P-core gives the same within ~10%):

| K | 1 | 2 | 4 | 8 | 16 | per extra column |
|---|---|---|---|---|---|---|
| per_column | 0.54–0.56 | 0.94–0.95 | 1.61–1.88 | 3.17–3.89 | 6.18–8.50 | 0.36–0.53 |
| decode_once | 0.51–0.62 | 0.59 | 0.82–0.83 | 1.47 | 3.15–3.19 | 0.07–0.18 |
| once_vnni16 | 0.54–0.65 | 0.59–0.75 | 0.77–0.98 | 1.45–2.01 | 3.02–4.05 | 0.06–0.23 |

- **Decoding once makes an extra column ~3x cheaper** (0.1–0.18 ms against 0.36–0.5 ms per 47 MB). At K = 2 the
  second column is almost free (0.59 vs 0.51–0.62): the K = 1 pass is memory-bound and the extra arithmetic
  hides under it. K = 4 costs 1.4–1.6x of K = 1, K = 8 2.4–2.9x, against 3x and 6–7x for the per-column path.
- **VNNI did not help** at this granularity: widening the activations to int16 doubles their loads, and the
  `vpdpwssd` chain per column is latency-bound with 1–2 columns. The cost per column is the multiply-add work
  of the AVX2 path, ~0.3–0.4 T MAC/s at 8 threads; this kernel is not yet near the core's peak, so a better inner
  loop (more columns per weight load, accumulating in registers across sub-blocks) is the next step if needed.
- (At K = 1 the 47 MB matrix streams at up to ~90 GB/s, above DRAM speed: part of it stays in the 25 MB L3
  between runs. The real model streams 9.7 GB, so its K = 1 is DRAM-bound and hides even more of the extra
  column work than this test shows.)

Scaled to the CPU's share of the model (~9.7 GB, 205 such matrices), *estimate*: an extra column costs ~20–35 ms
instead of ~155 ms (vec_dot) or a fixed ~720 ms (tiled, padded to 16). That would put T(3), MTP's pass, near
~290 ms instead of 528 ms. The next section puts the kernel into ggml and measures it.

### Round 1: the decode-once kernel inside ggml (`GGML_KCOL`), and MTP with it

The `decode_once` kernel went into a private copy of the fork's CPU backend (`kcol/kcol_patch.py`,
`kcol/kcol_patch2.py`; built CUDA-off as `libggml-cpu.so` only and loaded with `LD_LIBRARY_PATH`, the shared tree
untouched). It hooks `ggml_compute_forward_mul_mat_one_chunk`: for IQ4_XS weights and 2..N columns
(`GGML_KCOL=N`) each thread's rows are dotted into all columns in groups of up to 8. The arithmetic and the
float summation order per column are exactly those of `ggml_vec_dot_iq4_xs_q8_K` (int32 per-block sums, one
`fma` per block, same horizontal sum), so **results are bit-identical to the stock K < 8 path**. Other weight
types (37% of the CPU-side bytes in this UD mix: IQ3_S, Q4_K, IQ3_XXS, ...) still run vec_dot per column.

T(K), CPU matmuls only (offload off), depth 1024, two interleaved repeats (`pp_kcol.csv`; `libonly` = the private
library without the env var, to check the build itself changes nothing):

| K | 1 | 2 | 3 | 4 | 6 | 8 | 12 | 16 |
|---|---|---|---|---|---|---|---|---|
| stock | 227–232 | 376–377 | 524–529 | 679–686 | 985–988 | 1005–1010 | 1036–1039 | 1058–1075 |
| libonly | 221–229 | 378–379 | 527–538 | 682–692 | 992–1000 | 1016–1059 | 1021–1069 | 1069–1088 |
| `GGML_KCOL=16` | 224–226 | **334–338** | **447–448** | **564–571** | **799–807** | 1059–1063 | 1555–1570 | 2043–2055 |
| stock, depth 8192 | 266 | 444 | 617 | 796 | – | 1273 | – | 1562 |
| `GGML_KCOL=16`, depth 8192 | 268 | 408 | 551 | 696 | – | 1299 | – | 2548 |

- **K = 2–6 passes are 11–19% cheaper**; the extra column costs ~110 ms instead of ~150 ms. That is less than the
  3x the microbenchmark promised, for a measurable reason: only the IQ4_XS tensors (63% of CPU bytes) use the
  new kernel. If the IQ4_XS part of the per-column cost dropped 3x, the saved ~40 ms says it was ~55–60 ms of the
  ~150 ms; the other ~90–95 ms per column is the IQ3_S / IQ3_XXS / IQ2 / K-quant tensors, whose vec_dots (grid
  gathers for the IQ3/IQ2 types) are slower per byte. **The next bottleneck for short passes is the low-bit IQ
  tensors of the "UD" mix**, not IQ4_XS.
- From 8 columns the tiled kernel is better (K = 16: 1.06 s against 2.05 s), so the right setting is
  `GGML_KCOL=7`: decode-once below 8, tiled from 8.

Server, 512 greedy tokens, one lock hold, idle box (`results.csv` rows `k_*`):

| prompt | plain | MTP n2 (stock) | MTP n2 + KCOL | MTP n3 + KCOL | output |
|---|---|---|---|---|---|
| A_new | 4.22 | 4.89 (1.16x) | **5.69 (1.35x)** | 5.74 (1.36x) | KCOL = stock MTP (md5); n3 differs (near-tie) |
| C_tests | 4.07 | 5.13 (1.26x) | **5.95 (1.46x)** | 6.09 (1.50x) | all identical to plain |
| D_prose | 4.20 | 4.05 (0.96x) | 4.72 (1.12x) | 4.16 (0.99x) | MTP differs from plain (known near-tie) |
| E_shell | 4.35 | 5.22 (1.20x) | **6.27 (1.44x)** | 5.49 (1.26x) | identical |
| E_tool | 4.13 | 4.85 (1.18x) | 5.69 (1.38x) | **6.12 (1.48x)** | identical |

- **MTP goes from 1.16–1.26x to 1.35–1.46x on code and tool calls** with a bit-identical kernel. Outputs match
  stock MTP exactly (same md5 on every prompt), so the gain is free of quality questions beyond the ones MTP
  already has. End to end with a cold 2.2k prefill: E_tool 32.7 → 27.9 s (1.17x), E_shell 17.8 → 16.8 s.
- n3 helps where acceptance is high (C_tests, E_tool) and hurts prose; with T(4)/T(3) now 1.26 instead of
  1.30, the third draft token pays only above ~80% acceptance.
- (Stock MTP here, 1.16–1.26x, is better than the "wash" of the earlier runs: those ran next to other labs' CPU
  jobs, and the K = 2–4 regime is the most load-sensitive one, see Result 1.)

What this means for the bottleneck chain: on this CPU the cost of a K-token pass is set by the per-column
arithmetic of whichever quant types sit on the CPU. Decoding once per weight fixes IQ4_XS; the low-bit IQ types
need the same treatment (decode the grid entries once, dot K columns), or a quant mix without them on the CPU side.
For an FPGA weight engine the lesson carries over directly: the decode stage should run once per weight and fan
out to K MAC lanes, and the expensive decoders (grid lookups) are the ones that most need it.

### Round 1: the same for IQ3_XXS and IQ3_S, and MTP at ~2x

The profile named the next bottleneck, so the decode-once treatment went to the two IQ3 types too
(`kcol/kcol_patch3.py`: the stock AVX2 vec_dots with the grid gathers and sign masks done once per 64 values and
the `sign / maddubs / madd` per column; same float order, bit-identical). `GGML_KCOL=7 GGML_KCOL_LOWBIT=1`.

T(K), CPU matmuls only, depth 1024, two interleaved repeats (`pp_kcol2.csv`, ms; other agents were compiling on
the box during this hold, load 4–7, so the first repeat of each config reads high):

| K | 1 | 2 | 3 | 4 | 6 | 7 | 8 (tiled) |
|---|---|---|---|---|---|---|---|
| stock | 227–252 | 376–402 | 525–560 | 682–731 | 1003–1063 | 1152–1237 | 1024–1158 |
| IQ4_XS decode-once | 228–248 | 334–338 | 451–452 | 564–575 | 809–823 | 939–952 | 1000–1031 |
| + IQ3_XXS, IQ3_S | 223–230 | **275–281** | **338–339** | **393–395** | **530–536** | **601–621** | 1024–1026 |

**T(2) is now 1.22x a plain step, T(3) 1.49x, T(4) 1.73x** (stock: 1.66x, 2.31x, 3.0x). An extra column costs
~55–60 ms instead of ~150. At K = 7 the new path is 40% below the tiled kernel, so the threshold should move up
(to ~12; not measured).

Server, 512 greedy tokens (rows `k2_*`; plain from the `k_plain` run of the same afternoon, same box state):

| prompt | plain | MTP n2 stock | MTP n2 + decode-once (3 types) | MTP n3 + decode-once | chain (n-gram 6 + MTP n2) + decode-once, MIN_BATCH 8 |
|---|---|---|---|---|---|
| A_new | 4.22 | 4.89 | **7.37 (1.75x)** | **8.11 (1.92x)** | 7.06 |
| C_tests | 4.07 | 5.13 | **7.49 (1.84x)** | **8.45 (2.08x)** | 6.08 |
| D_prose | 4.20 | 4.05 | 6.19 (1.47x) | – | – |
| E_shell | 4.35 | 5.22 | **8.12 (1.87x)** | 7.62 (1.75x) | – |
| E_tool | 4.13 | 4.85 | 7.60 (1.84x) | **8.83 (2.14x)** | 6.12 |
| B_edit, full file | 3.99 | – | – | – | 19.12 (4.79x; was 18.06) |

- **Every MTP output is md5-identical to stock MTP** (A_new `c54df49042ff`, C_tests = plain, E_* = plain,
  D_prose `eac73a46a95f`); n3 changes A_new as before. The kernels change nothing but time.
- **MTP is now ~1.75–2.1x on code and tool calls on this box**, from a wash. End to end with a cold 2.2k
  prefill: E_tool 32.7 s → 22.9 s (1.43x), E_shell 17.8 → 15.8 s. The *model* in Result 4 said a flat verifier
  gives MTP ~2.3x; a CPU kernel that stops redoing the dequantization per column gets most of the way there.
- **n3 pays now** on high-acceptance prompts (C_tests, E_tool, A_new), since T(4)/T(3) dropped to 1.16.
- **The n-gram + MTP chain now loses to MTP alone** off the copy prompts (C_tests 6.08 vs 7.49): its 6-token key
  fires on accidental matches and sends 7–49-token passes, which still cost ~1 s (tiled or PCIe) against ~0.34 s
  for an MTP pass. The chain should only send long drafts when the n-gram is confident (the gate in Result 4), or
  pass long drafts through the decode-once path in groups of 8 (T(16) would be ~2x T(8), not a flat 1 s).
- **What is left per extra column** (~55 ms; split is an *estimate* from the per-type profile): the IQ4_XS decode-once arithmetic (~25 ms), the types still on
  vec_dot (Q4_K, IQ2_S, IQ2_XS, Q3_K, Q5_K, ~15 ms), the DeltaNet recurrence, attention and the GPU's 18 layers.
  The next steps are the remaining types and a better inner loop (e.g. 2 rows x K columns per weight load so the
  activation loads are shared too).

### Round 1: verification cost at agent context lengths (depth sweep)

`llama-bench -p K -n 0 -d D`, -ngl 18, -fa 1, 8 threads, default offload threshold (32, so every K here stays on
the CPU), `pp_depth.csv`, ms:

| depth | KV | K=1 | 2 | 4 | 8 | 16 | per extra token, K 8→16 |
|---|---|---|---|---|---|---|---|
| 1k | q8_0 | 220 | 336 | 544 | 841 | 889 | 6 |
| 1k | f16 | 220 | 322 | 594 | 1023 | 1065 | 5 |
| 8k | q8_0 | 266 | 379 | 645 | 1003 | 1229 | 28 |
| 8k | f16 | 267 | 428 | 764 | 1292 | 1816 | 66 |
| 32k | q8_0 | 442 | 756 | 1463 | 2656 | 4544 | **236** |
| 32k | f16 | 527 | 815 | 1660 | 2946 | 5094 | **269** |

- **At 32k every extra verify token costs ~240 ms of attention**, more than a whole plain step at 1k (220 ms).
  The K = 1 column says the same thing from the other side: a plain step grows by ~220 ms between 1k and 32k.
  The CPU flash-attention kernel handles each query separately, so K queries cost K times the attention work;
  nothing is shared across the K tokens of a pass.
- It is compute, not bytes: the q8_0 KV of the ~12 CPU-side full-attention layers at 32k is ~0.8 GB, ~14 ms at
  62 GB/s, against ~236 ms measured. f16 KV is slower than q8_0 here, not faster (more bytes, same arithmetic).
- The attention share grows faster than linearly from 8k to 32k (28 → 236 ms per token for 4x the depth),
  consistent with the KV slice of the CPU layers falling out of the 25 MB L3 somewhere past 8k.

The `flat + 8%` model of Result 4 assumed the non-weight work per extra token was a fixed ~8% of a step. Refit
with T(K, D) = W + K a(D), a(D) from the slope above and W = T(1, D) − a(D) (~205–240 ms at every depth,
consistent with weights alone), and replayed on the full-length B_edit / B_doc streams (`sim_depth.py`,
`sim_depth.csv`; n-gram key 6, draft 48, cheap rollback assumed; MTP n2 at 2.9 accepted per 3-token pass):

| depth | plain tok/s | B_edit n-gram, flat weights, per-token attention | same, attention batched over K | MTP n2, per-token / batched |
|---|---|---|---|---|
| 1k | 4.55 | 9.6x | 15.0x | 2.75x / 2.90x |
| 8k | 3.76 | 4.7x | 15.0x | 2.39x / 2.90x |
| 32k | 2.26 | **1.25x** | 15.0x | **1.40x** / 2.90x |

(B_doc: 5.1x, 3.1x, 1.0x per-token, 6.5x batched.) **The ~20x ceiling and the FPGA K-lane design were sized at a
1k context, and they hold only if attention is also shared across the K queries.** At the 8k–32k contexts an agent
lives in (system prompt, tool schemas, files), a verifier that reads the weights once but runs attention per
query gains 1.0–1.4x at 32k. So the K-lane engine needs a K-query attention path (each KV block read once and
dotted with K queries, the same trick as for weights), or attention must stay on a device that already batches
it (the GPU: measured next, `pp_p2.csv`).

**Attention on the GPU** (P2 placement: `-ngl 99 -ot "ffn_=CPU;output\.weight=CPU"`, i.e. FFNs and lm_head on the
CPU, every attention and DeltaNet projection plus the KV cache on the GPU; `pp_p2.csv`, ms):

| depth | KV | K=1 | 2 | 4 | 8 | 16 |
|---|---|---|---|---|---|---|
| 1k | q8_0 | 217 | 312 | 570 | 1060 | 1047 |
| 8k | q8_0 | 226 | 316 | 533 | 856 | 871 |
| 8k | f16 | 219 | 308 | 521 | 857 | 927 |

- **Depth stops mattering at 8k**: T(1) 226 vs 266 ms and T(16) 871 vs 1229 ms with CPU attention. The weights
  (FFNs on the CPU) are again the whole cost, so the decode-once kernels apply unchanged.
- Plain decode with this placement: **4.53 tok/s at depth 0 and 4.52 at 2k** (`tg_base.csv`, row `p2`), the
  best plain number measured on this box.
- **32k did not fit** in 6 GB: attention + DeltaNet weights (3.8 GB) + the 32k KV + the compute buffer
  (1.0–1.4 GB even at ubatch 64) ran out of VRAM. A slimmer placement (only the 16 full-attention layers' weights
  and the KV on the GPU) was queued and then cancelled when the shared lock stayed busy for over an hour; it is
  the first thing to run next round. Until then the 32k row of the table above (CPU attention) is the measured
  case, and the GPU-attention 32k case is open.

### Round 1: the "~4.7 tok/s" baseline

No configuration reproduces it. `llama-bench -n 64`, 3 repeats, idle box (`tg_base.csv`):

| -ngl | KV | depth 0 | depth 2048 |
|---|---|---|---|
| 18 | q8_0 | 4.46 ± 0.22 | 4.13 |
| 18 | f16 | 4.26 | 4.16 |
| 22 | q8_0 | 4.45 | 4.34 |
| 22 | f16 | 4.41 | 4.38 |

Server plain decode at ~1.8–2k depth (this lab's runs): 3.93–4.07 tok/s, ~3–5% below llama-bench at depth 2048
(sampling, HTTP, logging at `-lv 4`). The 4.7 figure (task context, repeated in `hashing.md`) has no recorded
config; it may predate the current fork commit. Use **4.45 at depth 0, 4.1–4.3 at 2k, ~4.0 for server runs**.
-ngl 18 vs 22 costs ~0–5% at depth 2k, so the lookup lab's layout choice does not inflate its ratios.

### Round 1: not run, and the next experiments in order

Not run this round (reasons: lock time went to the kernel work, which moved every speculative number):
the `need_n_rs_seq` patch (predicted net loss, see snapshots), the ngram-cache `begin()` fix, the adaptive /
confidence-gated chain, the `MIN_BATCH` sweep under idle and loaded CPU, MTP draft-vocabulary restriction
(hashing lab), sparse-attention quality at 32k and the ffn-sparsity agent-turn set (ffn-sparsity lab).

Next, in the order the measurements point:

1. **Decode-once for the remaining CPU types** (Q4_K, IQ2_S, IQ2_XS, Q3_K, Q5_K) and a 2-row x K-column inner
   loop; raise the tiled threshold to where decode-once stops winning (~12). Expected: T(3) toward ~1.3x a
   plain step, MTP n3 above 2x.
2. **Re-gate the n-gram + MTP chain for the new T(K):** long drafts only on confident matches, through the
   decode-once path in groups of 8; re-run the simulator with the new T(K) table first.
3. **Recurrence-only rollback** (keep per-token DeltaNet inputs, replay only the recurrence): removes restores.
4. **K-query attention on the CPU** (one KV pass for K queries) or attention on the GPU for long contexts; the
   depth sweep says this decides speculation at 8k–32k.
5. **Upstream candidates:** the decode-once kernels are bit-identical to stock and help any CPU speculative or
   small-batch decode (MTP, n-gram, parallel slots); the IQ3 ones help every low-bit "UD"-style mix.

## Recommended config, paired measurement

Both runs in one lock hold, one after the other, same prompts, 512 greedy tokens (`results.csv`: `final_base`,
`final_best`; `passes.csv`). The plain run started with another lab's single-thread job still running (load 11.6
at start, gone by the end); the speculative run had the box to itself, so the small ratios (≤ 1.1x) are within
load noise.

| prompt | plain tok/s | best tok/s | ratio | tok/pass | output vs plain |
|---|---|---|---|---|---|
| A_new (new Rust code) | 4.10 | 4.77 | 1.16x | 2.71 | differs from token 23 (MTP near-tie) |
| B_doc (reprint with docstrings) | 4.06 | **21.37** | **5.27x** | 17.7 | identical |
| B_edit (reprint with a new column) | 4.06 | **23.64** | **5.83x** | 20.5 | identical |
| C_boiler (C VM boilerplate) | 4.21 | 5.24 | 1.25x | 2.88 | identical |
| C_tests (pytest for the pasted file) | 4.06 | 4.41 | 1.09x | 2.84 | identical |
| D_prose | 4.19 | 4.06 | 0.97x | 2.25 | differs (MTP near-tie) |
| E_shell (tool call) | 4.33 | 4.66 | 1.08x | 2.70 | identical |
| E_tool (tool call) | 4.13 | 4.44 | 1.08x | 2.77 | preamble sentence differs; the `edit_file` call is identical and valid JSON |

Versus ngram-simple defaults (14.9–15.3 tok/s on the edits), the gain comes from the 6-token key (copies start
sooner; 25–29 passes instead of 66–67), MTP between copies, and the lower offload threshold. The 6-token key costs
something on C_tests: it drafted on 162 steps with 37% acceptance, plus 17 checkpoint replays (with the 12-token key in the
chain run C_tests was 4.57 tok/s, 1.13–1.22x depending on which plain run it is compared with). A per-prompt-type key length, or the confidence gate discussed in Result 4,
would recover that.

## Setup

- Model: Qwen3.8-27B UD-IQ4_XS (`qwen35` arch: Gated DeltaNet linear attention in 3 of 4 blocks, full attention
  every 4th block, one MTP block). llama.cpp fork at commit `74dba4ded` (uncommitted local kernel experiments in
  the tree are env-gated and were off unless stated).
- Box: i7-12700 (8 P-cores used, `-t 8`), DDR5 dual channel, RTX 3050 6 GB. `-ngl 18 -fa on -ctk q8_0 -ctv q8_0
  -c 8192 -np 1` for every server run, so plain decode, MTP and n-gram runs share one layout (MTP needs the VRAM
  that `-ngl 22` would use).
- Greedy decoding (`temperature 0, top_k 1`), 512 generated tokens per prompt, `cache_prompt false`.
- The box was shared with two other labs during this work. Their CPU jobs (two single-thread Python processes at
  100%) slowed plain decode by up to ~15% in some runs. Every run logs the load (`logs/*.load`); comparisons
  below say when they are within one run (same load) or across runs.

### Prompt suite (`prompts/`)

| id | kind | what the model has to write |
|---|---|---|
| A_new | new code from a spec | Rust token-bucket rate limiter with docs and tests |
| B_edit | edit a pasted 214-line Python file | add a `priority` column through the file, output the whole file |
| B_doc | edit a pasted file | add one-line docstrings, output the whole file |
| C_tests | repeat-heavy | pytest file for the pasted module, one test per behaviour |
| C_boiler | repeat-heavy | C stack VM: 32-opcode enum, name table, switch with one case per opcode |
| D_prose | prose | 500-word explanation, no code |
| E_tool | agent tool call | after a `read_file` tool result, emit `edit_file` calls (arguments copy the file) |
| E_shell | agent tool call | after a `read_file` tool result, emit a `run_shell` call to run the self-test |

`jobqueue.py` (the pasted file) was written for this lab.

## What the fork offers (read from `common/speculative.cpp`, `common/ngram-*.cpp`, server)

`--spec-type` takes a comma list; the list is a **priority chain**: n-gram types are tried first, in the order
simple, map-k, map-k4v, mod, cache, then model drafters (MTP etc.). The first that returns a draft wins that step,
so `ngram-simple,draft-mtp` means "copy if the context offers a copy, else ask MTP".

| type | how it drafts | default |
|---|---|---|
| `ngram-simple` | most recent earlier occurrence of the last n tokens; draft the m that followed (needs ≥ n of them) | n 12, m 48 |
| `ngram-map-k` | same match, but the draft for a key is capped at what was accepted the last time this key drafted | n 12, m 48 |
| `ngram-map-k4v` | keeps up to 4 different continuations per key, drafts the dominant one only if it has ≥ 2/3 of the hits | n 12, m 48, min hits 1 |
| `ngram-mod` | hash table n-gram → next token (4M entries, shared), chained up to n_max; no draft if the chain is shorter than n_min | n_match 24, n_min 48, n_max 64 |
| `ngram-cache` | the old `lookup` example: 1–4-gram counts from the context, optional static (`-lcs`) and dynamic (`-lcd`) files, chained to 8 tokens with count/percentage thresholds | 8 tokens |

The standalone `llama-lookup*` tools are not built in this tree; the server types cover the same algorithms
(`ngram-cache` is the `llama-lookup` algorithm).

Two details in the server matter a lot on this model:

1. **Rollback on a hybrid model.** DeltaNet layers keep a recurrent state, which cannot be "un-decoded". The fork
   keeps `n_rs_seq` per-position recurrent snapshots so a partly rejected draft can roll back cheaply, but only
   when a *model* drafter (MTP, EAGLE3, DFlash) is in the list: `need_n_rs_seq()` returns `draft.n_max` for those
   and 0 for n-gram types. With n-gram drafting alone, every partly rejected draft takes the other path: restore a
   full checkpoint of the sequence state, then re-decode the accepted tokens in one more pass ("replay"). A replay
   costs one extra target pass; it also yields one extra token, so it is not a total loss.
2. **`ngram-cache` has two state bugs in the server integration.**
   (a) It barely learns from generated text: each draft call adds only n-grams lying wholly inside the newly
   appended chunk (`common_ngram_cache_update(..., tokens_new, tokens_new.size())` on the chunk alone). Chunks are
   1 to a few tokens, so 2- to 4-grams from the output almost never enter the cache.
   (b) **Its state survives across requests.** `begin()` is a no-op, so the context cache keeps the previous
   request's n-grams, and `cache_size` keeps the previous request's length: the new prompt is indexed only from
   that position on. In the box run (one server, prompts in a row) B_edit came right after A_new (584 tokens), so
   the first ~585 tokens of the pasted file were never indexed and the cache drafted Rust statistics into a Python
   reprint. The simulator reproduces the measured result exactly when it carries the state over (B_edit 1.10 and
   C_tests 1.07 tokens per pass, measured 1.10 and 1.07); with a fresh state per request the same algorithm gives
   6.17 tokens per pass on B_edit. Fix: reset the per-sequence state in `begin()`.

## Method

- `bench.sh`: start `llama-server` with a config, run the suite through `client.py` (one JSON per prompt with
  `return_tokens`), stop the server. `LLAMA_TRACE=1 -lv 4` logs every verification step (`accepted a/k`, and
  `(restore checkpoint)` when a replay follows). `parse_log.py` turns that into passes and tokens per pass.
- `sim.py`: at temperature 0 the output is fixed, so a drafter's acceptance at every step is determined by the
  baseline token stream: accepted = longest common prefix of its draft and the real continuation. The simulator
  replays the drafters (ngram-simple, map-k, mod, cache, a longest-suffix drafter) on the baseline streams and
  prices each step with a cost model for one target pass of K tokens, T(K). This sweeps hundreds of configs in
  seconds; the box runs validate it.
- Cost models: `measured` (the T(K) curve below), `flat` (T(K) = T(1): a weight engine that reads each weight once
  for all K vectors and has free compute), `flat+8%` (T(K) = T(1)·(1 + 0.08·(K−1)): the same, but the ~8% of
  decode that is not weight matmuls — attention, DeltaNet recurrence, norms, sampling — scales with K).

## Result 1: verifying K tokens is not cheap on this box

`llama-bench -p K -n 0 -d 1024` (one forward pass of K tokens at depth 1024), `pp_sweep.csv`:

| K | 1 | 2 | 3 | 4 | 6 | 8 | 12 | 16 | 24 | 32 |
|---|---|---|---|---|---|---|---|---|---|---|
| T(K) ms, ngl 18 | 239 | 344 | 468 | 591 | 872 | 961 | 994 | 1019 | 1830 | 1148 |
| T(K)/T(1) | 1.00 | 1.44 | 1.96 | 2.48 | 3.65 | 4.02 | 4.16 | 4.27 | 7.66 | 4.81 |
| T(K) ms, ngl 22 | 225 | 327 | 495 | 695 | 1005 | 1091 | 1116 | 1142 | 1917 | 1062 |

Second sweep, 50 minutes later, while another lab ran a 4-thread CPU job (`pp_fine.csv`, ms):

| K | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 10–16 | 20–31 | 32 | 40–64 |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| T(K) | 247 | 357 | 600 | 768 | 933 | 1114 | 1283 | 1229 | 1215–1263 | 2043–2187 | 1179 | 1201–1241 |
| T(K)/T(1) | 1.00 | 1.45 | 2.43 | 3.12 | 3.78 | 4.52 | 5.21 | 4.98 | 4.9–5.1 | 8.3–8.9 | 4.78 | 4.9–5.0 |

Speculative decoding only pays when checking K drafted tokens costs much less than K plain steps. Here a pass of 2
tokens costs ~1.45 plain steps and a pass of 4 costs 2.5–3.1. The shape has three regimes:

- **K = 2–7: each extra token costs ~0.5–0.7 of a plain step.** The CPU holds 47 of the 65 blocks (64 + MTP).
  Its IQ4_XS dot product is close to compute-bound already at K = 1 (*estimate*: the memory floor for one step is
  ~180 ms, ~9.7 GB of CPU-side weights at ~62 GB/s plus the GPU share; a step takes ~245 ms), so every extra
  column is nearly another pass over the CPU share of the weights, at compute speed rather than memory speed.
  **Corrected (round 2, `round2.md` P1):** the IQ4_XS kernel itself is memory-bound at K = 1 (one gate matrix
  streams at 71 GB/s on 8 threads). The gap to the byte floor comes from the UD mix's IQ3_S / IQ3_XXS / IQ2_S
  tensors (15% of the bytes, 32–45 GB/s, ~10% of decode time) and non-matmul work. What is compute-bound is each
  *extra* column: `vec_dot` decodes every block again per column. This regime is also **sensitive to other CPU load**: K = 1 slowed 3% between the two
  sweeps, K = 3 slowed 28%, because a memory-bound pass leaves idle cores and a compute-bound one does not.
- **K = 8–16: flat at ~1.0–1.25 s.** Past 8 columns the per-column cost drops and the whole range costs about the
  same. The per-op profile below shows this is the CPU matmul itself: the same tensors take the same time at 8 and 16
  columns. The cause inside the generic kernel (16 × 16 tiles, no K-quant/IQ path in llamafile's sgemm) was not
  pinned down.
  **Corrected (round 1):** it is not the generic 16 x 16 kernel. From 8 columns ggml switches to a different
  kernel, the upstream tiled k-quant matmul, which always computes 16 columns. See "Round 1: which kernel runs at
  which K".
- **K ≥ 32: ~1.15–1.25 s, cheaper than K = 20–31.** ggml's CUDA backend takes over CPU-resident matmuls for
  batches ≥ `GGML_OP_OFFLOAD_MIN_BATCH` (default 32) and streams those weights to the GPU over PCIe. With the
  threshold forced to 2 (`pp_offload.csv`) every pass of 2–64 tokens costs 1.12–1.25 s (96: 1.32 s, 128: 1.41 s):
  **PCIe streaming is a flat-cost K-verifier already in the box**, at ~8.7 GB/s effective for the ~9.7 GB CPU
  share, i.e. ~4.6 plain steps per pass regardless of K. It beats the CPU for K ≥ ~8 and is worse below.

Where the time goes inside one pass (`GGML_CPU_NODE_PROFILE`, thread-0 wall time per CPU graph node, at depth 0
under the same background load; `prof_cpu_by_op.csv`):

| K | pass (bench) | CPU matmuls | per extra column | CPU other ops | GPU + transfers + sync |
|---|---|---|---|---|---|
| 1 | 244 ms | 183 ms | – | 25 ms | 36 ms |
| 2 | 380 ms | 302 ms | 119 ms | 29 ms | 49 ms |
| 4 | 737 ms | 612 ms | 143 ms | 35 ms | 89 ms |
| 8 | 1156 ms | 995 ms | 116 ms | 53 ms | 108 ms |
| 16 | 1199 ms | 1019 ms | 56 ms | 73 ms | 107 ms |

The CPU matmuls are 75–85% of every pass and all of the growth. The three FFN matrices alone go from 130 ms (K = 1)
to 720 ms (K = 16). A CPU matmul pass at K = 16 does ~20 G MACs per column in 64 ms per column: ~0.3 T int8
MAC/s, far below what 8 cores with AVX-VNNI can issue (*estimate* ~2 T MAC/s). The non-matmul CPU work (DeltaNet
recurrence, norms, copies) grows from 25 to 73 ms (GATED_DELTA_NET 2.3 → 21 ms, linear in K), i.e. ~3 ms per extra
token, ~1.3% of a plain step: smaller than the 8% assumed in the `flat+8%` model, which is therefore pessimistic
for the CPU part (it also covers GPU-side attention and the output layer).

A local env-gated CPU kernel experiment in the tree (`GGML_G53C_DENSE=1`, AVX-VNNI row dots for ≤ 8 columns) did not
change the shape (K = 2: 382 ms, 4: 682, 8: 1197; `pp_dense.csv`): it still runs the dequantize + dot once per
column.

## Result 2: measured on the box

Server runs, 512 greedy tokens each (`results.csv`, logs in `logs/`). "tok/pass" is generated tokens per target
forward pass (replays counted as passes), from `parse_log.py`.

| prompt | plain tok/s | MTP n2 tok/s (mean len) | ngram-simple tok/s (tok/pass) | ngram-map-k tok/s | ngram-mod tok/s (tok/pass) |
|---|---|---|---|---|---|
| A_new (new code) | 4.20 | 4.03 (2.68) | 3.58 (1.00, no drafts) | – | – |
| B_doc (edit, whole file) | 4.07 | 4.01 (2.96) | **15.34** (7.76) | 14.55 | 10.87 (3.68) |
| B_edit (edit, whole file) | 3.92 | 4.34 (2.98) | **14.87** (7.64) | 14.01 | 11.65 (4.38) |
| C_boiler (boilerplate) | 4.13 | 4.29 (2.89) | 3.48 (1.00, no drafts) | – | – |
| C_tests (tests for pasted file) | 3.75 | 4.24 (2.89) | 3.30 (1.03) | 3.07 | 3.71 (no drafts) |
| D_prose | 3.94 | 3.40 (2.24) | 3.49 (1.00, no drafts) | – | – |
| E_tool (agent edit call) | 3.74 | 4.40 (–) | 3.31 (65 drafted, 3 accepted) | 3.35 (no drafts) | 3.73 (no drafts) |
| E_shell (agent shell call) | 3.96 | 4.72 (–) | 3.48 (48 drafted, 3 accepted) | 3.33 (no drafts) | – |

(E rows come from a later set of runs; "–" = not run.)

`ngram-cache` (measured, same box): A_new 3.47, B_edit **2.27**, C_tests **2.00**, D_prose 3.27 tok/s; 0–10% of
drafted tokens accepted, 84–110 checkpoint restores per 512 tokens. Slower than plain everywhere, including the
reprint prompt, because of the stale-state bug above. It also changed the output of A_new and D_prose (see below).

Plain decode varied between runs because of the other labs' CPU jobs: in the ngram-simple run the prompts that drew
no drafts at all (A_new, C_boiler, D_prose) ran 12–17% slower than in the plain run, which is load, not drafting.
Within the ngram-simple run, B_edit is 4.2x the speed of the undrafted prompts; against the plain run it is 3.8x.

What the logs show:

- **ngram-mod copies later.** With n_match 24 / n_min 48 it needs a 24-token match and a 48-token chain before
  drafting, so it drafted 7–9 times (~61-token drafts, 71–88% accepted) and left 105–130 tokens to plain steps:
  3.7–4.4 tokens per pass, ~25% behind ngram-simple, as the simulator predicted for B_edit (4.61; it predicted
  5.28 for B_doc, where the real hash table's low-acceptance resets cost more than the model of it).
- **Edit-and-reprint is where lookup pays.** ngram-simple drafted 11–12 times in B_edit and B_doc, mostly full 48-token
  drafts, accepted 84–89% of drafted tokens, and produced 7.6–7.8 tokens per pass. The offline simulator
  predicted 7.76 (B_edit) and 7.88 (B_doc) tokens per pass for the same streams (exact replay of the algorithm), so the
  simulator can be trusted for sweeps.
- **Everything else draws (almost) no drafts** with the default 12-token key: new code, boilerplate and prose never
  repeat 12 tokens of earlier text. C_tests drew 4 drafts with 10% acceptance; each partly rejected one forced a
  checkpoint restore and a replay, so the run was slightly slower than plain.
- **One full 48-token draft costs ~1.26–1.36 s** (49-token pass plus a 150 MiB recurrent-state checkpoint) and
  yields 49 tokens: 37 tok/s while copying. The 53 tokens that the model had to write itself at the edit points
  took plain steps, ~13 s of the 34 s.
- **MTP alone is a wash on this box.** Mean accepted length 2.7–3.0 (acceptance 85–100% on code, 62% on prose), yet
  a 3-token MTP step took ~690 ms in that run against ~245 ms for a plain step, so 2.9 tokens per 690 ms ≈ plain
  speed. On prose it is slower than plain. Synthetic-acceptance runs (`--spec-synth-len`, MTP drafts always
  accepted, so every step verifies exactly k+1 tokens) give the server's real step cost: 427, 599, 770, 949 and
  1309 ms for 2, 3, 4, 5 and 7 tokens, within 0–70 ms of the bench T(K) measured in the same hour. So the MTP draft
  itself and the server add little; the step is expensive because T(3) is 2–2.4 plain steps, and more so when
  other jobs load the CPU. Even with every draft accepted, MTP tops out at 5.35 tok/s (k = 6) here.
- **Tool calls are MTP's best case.** E_tool / E_shell: plain 3.74 / 3.96 tok/s, MTP 4.40 / 4.72 (+18–19%,
  acceptance 84%, output identical), ngram-simple 3.31 / 3.48 (65 tokens drafted, 3 accepted: slower).
  **Corrected (round 1):** decode-only numbers. End to end, a cold single tool-call turn was slower in the best
  config (E_shell 17.9 → 18.3 s, E_tool 32.8 → 33.8 s), because MTP makes prefill ~8% slower and prefill
  dominates a short turn. In a cached multi-turn session MTP wins 15–18% end to end; see "Round 1: agent
  sessions".
- **Output equivalence at temperature 0.** ngram-simple, map-k and mod produced token-identical output to plain
  decoding on every prompt, including runs with partial accepts and checkpoint replays. ngram-cache changed A_new
  and D_prose; MTP changed 2 of 6 prompts (A_new at token 23: "A token-bucket rate limiter" vs "A thread-safe
  token-bucket rate limiter"; D_prose at token 144: "occurs is critical" vs "happens is crucial"). These are
  near-ties flipped by different arithmetic in a multi-token pass (batched kernels sum in a different order).
  Speculative decoding is lossless only up to the target's batch invariance: ngram-cache and MTP put short
  multi-token passes everywhere, including on near-ties, while ngram-simple/map-k/mod only batch on copied text,
  where the model is never close to a tie. (The fork has an "exact speculation" mode, `LLAMA_SPEC_EXACT`, not
  tested here.)

### Chaining n-gram and MTP (`--spec-type ngram-simple,draft-mtp --spec-draft-n-max 2`)

| prompt | plain | MTP alone | ngram-simple alone | chain | chain tok/pass | how the chain split the work |
|---|---|---|---|---|---|---|
| A_new | 4.20 | 4.03 | 3.58 | **4.48** | 2.68 | MTP only |
| B_edit | 3.92 | 4.34 | 14.87 | **17.40** | 15.06 | 13 n-gram drafts (36 tokens accepted per draft), MTP for the rest |
| C_tests | 3.75 | 4.24 | 3.30 | **4.57** | 2.91 | MTP, plus 2 n-gram drafts |
| D_prose | 3.94 | 3.40 | 3.49 | 3.73 | 2.25 | MTP only (62% acceptance) |

(tok/s; separate runs, so ±10% load noise between columns.) The chain is the best or equal-best config on every
prompt except prose: n-gram takes the reprinted blocks, MTP fills in the written tokens between them (B_edit went
from 67 passes with ngram-simple alone to 34), and having a model drafter in the list switches on the per-token
recurrent snapshots, so short partial accepts no longer need a checkpoint replay. **Clarified (round 1):** "short" means a rejected tail of at most 2 tokens: the snapshot depth is `need_n_rs_seq()` = `--spec-draft-n-max` = 2. A partly rejected 48-token n-gram draft still restores a checkpoint (final_best: C_tests 17 restores, A_new 6). See "Round 1: snapshots". Output matched plain decoding on
B_edit and C_tests; A_new and D_prose show the same MTP near-tie flips as MTP alone.

### The PCIe offload threshold decides half of the copy speed

Same drafter (ngram-simple defaults), same drafts and outputs, only `GGML_OP_OFFLOAD_MIN_BATCH` changed:

| threshold | B_doc tok/s | B_edit tok/s | C_tests tok/s | what runs where |
|---|---|---|---|---|
| never (100000) | 8.45 | 8.15 | – | 49-token passes on the CPU, ~3 s each |
| 32 (default) | 15.34 | 14.87 | 3.30 | 49-token passes streamed to the GPU over PCIe, ~1.3 s |
| 12 | **16.86** | **16.56** | 3.62 | also the 12–31-token replays and partial drafts |

Without offload, copying is half as fast: the CPU computes a 49-column pass in ~3 s, the GPU does it in ~1.2 s by
pulling the CPU's weights over PCIe. Moving the threshold down to 12 gains another ~10%. From the two T(K) sweeps
the break-even is K ≈ 12–16 on an idle box and K ≈ 6–8 when other jobs load the CPU, because the CPU path slows
under load and the PCIe path does not. This is a one-environment-variable win for anyone using lookup decoding on
a CPU+GPU split; ideally the threshold would follow measured pass times.

## Result 3: parameter sweeps (simulator, validated above)

Speedup over plain decode, modelled from the baseline token streams (`sim_base.csv`, `simsum.py`). Measured cost
model = the T(K) curve of Result 1; no recurrent snapshots (n-gram-only runs replay on partial accept).

| drafter | A_new | B_doc | B_edit | C_boiler | C_tests | D_prose |
|---|---|---|---|---|---|---|
| simple n2 m4 | 0.74 | 0.96 | 0.95 | 0.77 | 0.69 | 0.81 |
| simple n3 m8 | 0.73 | 1.54 | 1.49 | 0.71 | 0.71 | 0.94 |
| simple n4 m16 | 0.79 | 2.64 | 2.27 | 0.71 | 0.77 | 0.99 |
| simple n6 m48 | 0.92 | **4.05** | **4.04** | 0.97 | 0.87 | 1.00 |
| simple n8 m48 | 0.99 | 3.87 | 3.63 | 1.00 | 0.92 | 1.00 |
| simple n12 m48 (default) | 1.00 | 3.57 | 3.43 | 1.00 | 0.97 | 1.00 |
| map-k n3 m8 | 0.79 | 1.56 | 1.55 | 0.92 | 0.81 | 0.94 |
| map-k n12 m48 (default) | 1.00 | 3.57 | 3.43 | 1.00 | 0.97 | 1.00 |
| mod n8 (chain to 64) | 0.99 | 3.95 | 3.47 | 1.00 | 0.86 | 1.00 |
| mod n24 n_min 48 (default) | 1.00 | 2.94 | 2.61 | 1.00 | 1.00 | 1.00 |
| cache, fresh state per request | 0.92 | 1.58 | 1.73 | 0.99 | 0.69 | 0.87 |
| cache, generated text indexed | 0.65 | 1.62 | 1.76 | 0.84 | 0.68 | 0.63 |
| longest suffix match ≥ 6, draft 32 | 1.00 | 4.20 | 4.22 | 1.00 | 1.00 | 1.00 |

Why the numbers come out this way:

- **Short keys lose on this box.** A 2–4-token key matches all the time in code (identifiers, `self.`,
  indentation), but what follows the earlier occurrence is right only 15–25% of the time. Each wrong draft costs a
  multi-token pass (1.4x–2.5x a plain step) plus a replay, so short keys are slower than plain decoding on every
  prompt, including the edit prompts at n = 2.
- **Long keys are nearly free when they miss**, because they rarely fire: a 6–12-token match almost always means
  "the model is reprinting a block". The best key is 6–8 tokens with long drafts (32–48); the default 12/48 is
  within 15% of it. map-k's adaptive cap only helps when drafts are short and noisy, which this box can't afford
  anyway.
- **ngram-mod's defaults are tuned for long agentic rewrites** (it drafts nothing unless it can chain 48 tokens), so
  it starts copying later than ngram-simple and loses ~25% on the edit prompts here.
- **ngram-cache drafts on everything** (1–4-gram statistics with lax thresholds, up to 8 tokens), so on this
  verification cost curve it is the worst choice; its "fixed" variant drafts even more and loses more.
- **Draft length is all-or-nothing here.** Passes of 8 to 16 tokens cost about the same (~1 s), and passes of 32 or
  more go through the GPU offload path (~1.15 s), so once a copy is underway the draft should be long.

The acceptance structure behind this (longest-suffix drafter, `suffix.py`): when the longest earlier match of the
current suffix is 1–3 tokens, the first drafted token is right 15–23% of the time; at 4+ tokens it is right
50–100% of the time, and the mean accepted run is ~50 tokens. Copying is bimodal: either the model is reprinting
(long matches, long acceptance) or it is writing (short matches, near-zero acceptance).

**Upper bound with a perfect confidence estimate.** An oracle that knows how many tokens of the longest-suffix
continuation will be accepted, and drafts exactly the number that pays under the cost model:

| cost model | A_new | B_doc | B_edit | C_boiler | C_tests | D_prose |
|---|---|---|---|---|---|---|
| measured T(K) | 1.04x | 4.94x | 5.21x | 1.01x | 1.17x | 1.02x |
| flat | 1.07x | 16.5x | 28.4x | 1.03x | 1.36x | 1.03x |
| flat + 8% | 1.07x | 7.4x | 8.9x | 1.02x | 1.32x | 1.03x |

So the gated n-gram drafter (4.2x) already gets ~80% of what lookup can ever get on the edit prompts on this box,
and on new code, boilerplate and prose the *context does not contain the next tokens*: even a perfect lookup
drafter yields at most 1.03–1.36 tokens per pass. Those prompts need a model-based drafter.

## Result 4: the ceiling if verification read the weights once for K tokens

This is what an FPGA (or any) weight engine that streams each weight once and multiplies it into K activation
vectors would buy. *Model*, from the baseline token streams; plain decode = 4.1 tok/s.

| prompt | n-gram (key ≥ 6, draft 48) | MTP n2 alone | n-gram first, MTP otherwise | tok/s at 4.1 plain |
|---|---|---|---|---|
| **flat** (T(K) = T(1)) | | | | |
| A_new | 1.02x | 2.27x | 2.26x | 9.3 |
| B_doc | 10.9x | 2.51x | 19.7x | 81 |
| B_edit | 12.8x | 2.53x | 21.6x | 89 |
| C_boiler | 1.01x | 2.45x | 2.44x | 10.0 |
| C_tests | 1.18x | 2.45x | 2.71x | 11.1 |
| D_prose | 1.00x | 1.90x | 1.90x | 7.8 |
| **flat + 8% per extra token** | | | | |
| A_new | 0.97x | 2.00x | 1.83x | 7.5 |
| B_doc | 5.7x | 2.21x | 7.2x | 30 |
| B_edit | 6.0x | 2.22x | 7.2x | 30 |
| C_boiler | 0.99x | 2.16x | 2.09x | 8.6 |
| C_tests | 1.03x | 2.16x | 1.86x | 7.6 |
| D_prose | 1.00x | 1.67x | 1.67x | 6.9 |

Assumptions: MTP's measured mean accepted length per prompt (2.24–2.98); one MTP draft step of 2 tokens reads the
MTP block and the 834 MiB lm_head twice, ~18% of a pass's bytes; "flat + 8%" charges the non-matmul part of decode
(attention, DeltaNet recurrence, norms, sampling; ~8% of a plain step) once per token in the pass.

Reading it:

- **Flat verification turns MTP from a wash into ~2.3x on everything**, and makes the edit prompts ~20x. The FPGA's
  real job in speculative decoding is to make T(K) flat, not to make T(1) smaller.
- **With a flat verifier, the n-gram and model drafters stop competing.** Copies come from the context, everything
  else from MTP. The chain needs a confidence gate on the n-gram side: an ungated "longest suffix, draft 64"
  drafter fires on short accidental matches, blocks MTP for that step and loses (A_new 1.81x instead of 2.26x).
- **The next bottleneck is the per-token work that is not weights.** At 8% per extra token, a 49-token copy pass
  costs ~4.8 plain steps, and the edit prompts drop from ~20x to ~7x. Attention over the KV cache, the DeltaNet
  recurrence (which is sequential over the K tokens) and the 248k-entry softmax/argmax per position all scale with
  K. Those have to be made cheap per extra token (or K kept moderate) before long copy drafts pay fully.
- **On the edit prompts the remaining time is the new text.** In the measured ngram-simple B_edit run, 53 of 512
  tokens were written by the model at the edit points and took ~13 of 34 s. With a flat verifier the copied 448
  tokens cost ~17 passes, so the 53 written tokens would be ~75% of the time: MTP (or any drafter for *new*
  tokens) is what is left to speed up.

### What this box would need for a flat T(K)

The CPU holds 47 of 65 layers. With an FPGA taking ~13% of their rows, 87% of the CPU-side weights still go
through the CPU's kernel, so the system's T(K) is set by the CPU kernel, not by the FPGA. Two consequences:

1. The FPGA pipeline should accept K activation vectors per weight pass (K = 8–16 lanes; the XCKU5P has ~1,800
   DSPs against ~60 MACs/cycle per vector at full DDR4 rate, so 16 lanes fit). For the FPGA's own rows, T(K) is
   then flat up to the DSP limit.
2. During verification passes the FPGA's rows are cheaper than the CPU's (flat vs steep), so the row split that
   balances the two sides moves toward the FPGA as K grows. Capacity (2 GB) caps that; the split per matrix could
   still be chosen per pass size if the FPGA holds a larger slice than the K = 1 balance needs.

## Result 5: agent tool calls, and drafting from outside the context

### Tool-call turns (E_tool, E_shell)

After a `read_file` tool result holding the whole file, the model's next turn is short: one `edit_file` call with a
3-line `old_string` (87 tokens), or one `run_shell` call (27 tokens). map-k and mod drew no drafts on either; ngram-simple
drafted 48–65 tokens and 3 were accepted (both turns slower than plain). The simulator (exact replay of the same token streams) gives 1.05–1.35 tokens per pass
for the n-gram drafters; on this box that is 0.66–0.92x (slower than plain), with a flat verifier 1.05–1.5x.

Two reasons:

1. **The model keeps edits small.** It is trained to send a minimal unique `old_string`, so a tool call copies
   a few lines, not the file. Reprinting the whole file (B_edit) is what lookup is good at; agent-style edits avoid
   reprinting by design. Most of what an agent turn copies is the JSON boilerplate (`<tool_call>\n{"name": ...,
   "arguments": {"path": "...`), which also appears in the system prompt and earlier turns.
2. **Arguments are JSON-escaped copies.** `old_string` holds the file text with newlines as `\n` and quotes as
   `\"`, which tokenizes differently from the raw file in the tool result, so long n-gram keys never match. Adding
   a JSON-escaped tokenization of the tool result to the lookup index (index only, not the KV cache; tokenized with
   `bpe.py`, an offline tokenizer checked token-for-token against the server) raised E_tool from 1.26 to 1.36
   tokens per pass (n = 6 drafter). Small here because the copied string is short; it is the right fix for agents
   that do send large `old_string`/`content` arguments (whole-file writes).

### A corpus prior instead of the context (REST / static-cache idea)

`retrieval.py` and `ngramlm.py` draft from 1.75 M tokens of Python standard-library source (tokenized offline)
when the context has no ≥ 6-token match: either the continuation of the most recent corpus match (REST-like), or a
5-gram count model with backoff that chains while the top continuation has ≥ 50–90% of the counts (the `-lcs`
static cache taken further).

Result: almost nothing. On the non-copy prompts the corpus drafts add 0–6% tokens per pass (A_new 1.05, C_boiler
1.06, C_tests 1.04 at the loosest setting), with first-token acceptance of 4–43%. On this box every setting that
drafts at all is slower than plain decoding (0.75–0.96x); with a flat verifier the best is 1.06x. MTP, by
contrast, accepts 85–95% of its first draft token on the same prompts. Surface statistics of other people's
code do not predict what this model writes next at a useful rate; a model-based drafter does.

What would have to change for a corpus prior to pay: a much larger, closer corpus (the user's own repositories,
not the stdlib; REST used gigabytes) and a flat verifier that makes low-acceptance drafts free. Even then, it
competes with MTP for the same tokens. The FPGA's DDR4 could hold a large suffix-array datastore (2 GB is ~500 M
tokens), and one lookup per pass is microseconds, but that memory is wanted for weights; low priority.

## Negative results, and what would make each one pay

| tried | result | what would have to change |
|---|---|---|
| Short n-gram keys (2–4 tokens) | slower than plain on every prompt (0.69–0.96x, sim) | a flat verifier: then n = 2–3 gives 1.2–1.45x on new code, tests and boilerplate |
| `ngram-cache` (the `llama-lookup` algorithm) | measured 0.53–0.83x everywhere (stale state across requests); fixed state: still drafts on everything, 0.69–0.92x on non-copy prompts, 1.7x on reprints (sim) | the two state fixes, and a flat verifier |
| `ngram-mod` defaults (n_match 24, n_min 48) | starts copying late, ~25% behind ngram-simple on edits (sim) | these defaults suit very long agentic rewrites; for file edits use n ≈ 8 |
| MTP alone | ±10% on code, −14% on prose, +18% on tool calls | a flatter T(K) (K = 3 at ≤ 1.3 plain steps), or an idle CPU |
| Corpus prior (REST-like, static 5-gram) | ≤ 6% more tokens per pass, every drafting setting slower | a much larger, user-specific corpus and a flat verifier; still competes with MTP |
| JSON-escaped index for tool calls | 1.26 → 1.36 tokens per pass on E_tool | agents that send large `old_string`/`content` arguments |
| Dense local CPU kernel (`GGML_G53C_DENSE=1`) | no change in T(K) | a kernel that dequantizes once and multiplies K columns (see below) |
| Lookup on agent tool-call turns | no drafts or slower | whole-file writes; with minimal edits there is nothing to copy |

## Where the time goes, and the next bottlenecks

Measured B_edit with ngram-simple (34 s for 512 tokens): 14 copy passes of up to 49 tokens produced 448 tokens in
~17 s (~1.3 s each, PCIe offload path); 3 replays after partial accepts cost ~4 s; 53 tokens written by the model
at the edit points took 53 plain steps, ~13 s. Drafting itself is free (the hashing lab measured n-gram lookup at
30–70 ns with a hash table).

The chain of bottlenecks:

1. **Today: the CPU's per-extra-token cost (T(2)/T(1) = 1.45, T(3)/T(1) = 2–2.4).** It caps MTP at ~1.0–1.2x and
   forces n-gram drafting to be all-or-nothing. The profile shows the CPU matmuls are all of the growth, and even
   at K = 16 they run at ~0.3 T int8 MAC/s. A CPU kernel that dequantizes each IQ4_XS block once and dots it
   with K int8 activation columns would cut this: the integer MACs for one more column are ~20 G for the CPU-side layers, ~9 ms
   on 8 cores with AVX-VNNI (*estimate*), against ~105–120 ms per extra column now. This is a software experiment worth
   doing before any FPGA work, because it is the same "weights once, K vectors" structure.
2. **Then: the PCIe offload path as the verifier for big passes** (~1.2 s, ~8.7 GB/s). Fine for 49-token copies;
   a better CPU kernel would take over from it for K up to ~16–32.
3. **With a flat weight pass (FPGA or a good CPU kernel): the per-token non-weight work** (attention over the KV
   cache, the DeltaNet recurrence across the K tokens, norms, the 248k-entry output softmax/argmax per position)
   and the lm_head for K positions. At ~8% of a plain step per extra token, a 49-token copy pass costs ~4.8 plain
   steps; edits drop from ~20x to ~7x.
4. **On edit-type output, the tokens the model has to write itself** (here 10% of tokens, 38% of time today, ~75%
   with a flat verifier). Those need a model drafter (MTP) in the same chain, and the chain needs a confidence gate
   on the n-gram side so that accidental short matches do not block MTP.
5. **Hybrid-model rollback.** With n-gram-only drafting the fork keeps no per-token recurrent snapshots
   (`need_n_rs_seq()` is 0 unless a model drafter is listed), so each partial accept restores a 150 MiB checkpoint
   and replays. Adding `draft-mtp` to the chain turns on snapshots for up to `--spec-draft-n-max` rolled-back
   tokens; a lookup-only mode that also keeps snapshots (a one-line change in `need_n_rs_seq()`) would remove most
   replays for short drafts. (Simulated effect at 64 snapshots: +4–10% on the edit prompts.)

## Reproducing

On the box, with the lock: `./run.sh 22G 2700 "./bench.sh TAG 18 512 all --spec-type ngram-simple"` runs the suite
for one config (results appended to `results.csv`, logs in `logs/`, outputs in `out/`). `parse_log.py logs/TAG.log
NAMES` gives passes and tokens per pass. Offline: `sim.py out base > sim.csv`, `simsum.py sim.csv`,
`suffix.py out base`, `retrieval.py` / `ngramlm.py out base corpus.i32`, `cache_state.py out base`; `bpe.py
vocab.json out` checks the offline tokenizer against the server. `vocab.json` is dumped from the GGUF (see
`bpe.py`), the corpus is not committed. The baseline token streams are in `streams/` (`sim.py streams base` reproduces
`sim_base.csv` exactly).

Data files: `results.csv` (one row per run and prompt), `passes.csv` (passes, drafts, restores per run and prompt),
`steps.csv.gz` (every verification step: accepted/drafted, restore flag, log time), `loads/` (box load at the start
and end of each run), `pp_*.csv` (T(K) sweeps), `prof_*.csv` (per-op profile), `sim_base.csv` (simulator sweep).

