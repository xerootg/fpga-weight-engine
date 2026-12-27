# 08. DeepSeek-V4.1-Flash (`deepseek_v41`): Complete Mathematical & Full Multimodal `fwe-engine` Specification

Written Sunday 2026-12-27 (US Pacific) from primary checkpoints, reference TileLang/PyTorch kernels,
the official Rust `deepseek-recipe` protocol implementation, and the eleven constituent papers
(`DeepSeek-V4.1-Flash`, `DSpark` `arXiv:2607.05147`, `Engram` `arXiv:2601.07372`, `DeepSeek-V4`
`arXiv:2606.19348`, `mHC` `arXiv:2512.24880`, `HiSA` `arXiv:2603.28458`, `IndexCache`
`arXiv:2603.12201`, `YOIO` `arXiv:2606.06467`, `OCP Microscaling` `arXiv:2310.10537`,
`DeepSeek-V3.2` `arXiv:2512.02556`, and `YoCo` `arXiv:2405.05254`).

All hardware references use architectural descriptions only (no hostnames, addresses, local paths,
or network topology). Every equation below is cross-checked against `inference/model.py`,
`inference/kernel.py`, `inference/engram.py`, `inference/vision.py`, `inference/image_processor.py`,
`inference/convert.py`, and `deepseek-recipe` (`v0.2`) — where paper prose omits an epsilon, clamp,
sign transform, or axis transpose, the exact kernel formula is recorded explicitly.

Pins: `fwe-engine` `16536ec`; `deepseek-ai/DeepSeek-V4.1-Flash` (`96,085` tensors across `48`
SafeTensors shards, `510,286,023,000` bytes); `IeeeLane32` (`ieee-lane32@v1`) + `IeeeInt8Tile`
(`ieee-int8-tile@v1`) universal arithmetic standard (`07-universal-ieee-lane32-and-matrix-tiers.md`).

---

## 1. End-to-End Scope ("Full Model, Not Just Text")

Running `DeepSeek-V4.1-Flash` *fully* in `fwe-engine` encompasses **twelve** coupled subsystems:

1. **Checkpoint & Low-Precision Numeric Formats (§2):** SafeTensors / packed-store ingestion,
   OCP `MXFP4` (`E2M1` + `1x32` `UE8M0`, `4.25 bpw`) and `MXFP8` (`E4M3` + `32x32` `UE8M0`,
   `8.01 bpw`) weight decoders, exact `2 * E2M1 -> int8` widening onto `IeeeLane32` / `IeeeInt8Tile`,
   and the three runtime activation/KV quantizers (`FP8/32 UE8M0`, `FP4/16 E4M3`, `FP4/32 UE8M0`).
2. **Tokenizer & Surjective Engram Vocabulary (§3):** 3-stage sequential `Isolated` pre-tokenizer
   (`DeepseekV41Split`, requiring `\p{P}` and `\p{S}` Unicode category tables), segmented
   special-range tokenization (`129,280` vocab incl. `1,283` `AddedToken`s), and the deterministic
   `129,280 -> 99,092` canonical `Engram` token-ID projection.
3. **Multimodal Vision Pipeline (§4):** Pure-Rust header-bounded image decoding, `#FDFDFD` alpha
   blending, `ImageTokenSpec::v41` grid solver (`p = 14`, `r = 3`, `min_pixels = 544^2`,
   `max_tokens = 1024`), `(127, 127, 127)` centered bicubic pad, 32-layer bidirectional
   `DeepSeek-ViT` with split-half 2D-RoPE, channel-major `3x3` pixel-unshuffle `Aligner` (`GELU`),
   token-span expansion (`IMAGE_START`, `IMAGE`, `IMAGE_NEW_LINE`, `IMAGE_END`), and the two
   backbone modality couplings (`Engram` lookback barrier + `MoE` `bias_vl`).
4. **Single-Pass `mHC` (§5):** 4-stream Birkhoff-polytope Sinkhorn-20 residual stream with
   one-sublayer `pre_mix` shift, `pre + 1e-6`, `softmax + eps` seed, and weighted exit collapse.
5. **`Engram` Conditional Memory (§6):** `196.9B` static n-gram hash tables at Encoder layers
   `1` and `14`, multiplicative-XOR rolling hash into `24` prime-sized slices per module,
   branch-wise RMS dot + signed-sqrt sigmoid gating, and pre-Layer-0 deterministic I/O prefetch.
6. **Compressed Sparse Attention 2 (`CSA2`) (§7):** `Full`, `Reindex`, and `Reuse` layer modes,
   non-overlapping `Compressor` (`ratio in {1, 2}`), two-level `Hierarchical Sparse Indexer`
   (`2048 x 8 = 16,384` candidate pool at Layer 20 with newest-block `+inf` pinning), adjacent-pair
   tail-64 YaRN RoPE + conjugate output un-rotation, per-head `attn_sink`, and 8-group `wo_a`/`wo_b`.
7. **Causal Encoder-Decoder (`CED`) & `SWA Bounded Replay` (§8):** 20-layer Encoder + 20-layer
   Decoder prefill asymmetry (`7.90B` active prefill vs `16.13B` active decode), 128-token Decoder
   SWA Bounded Replay, and SWA-free persistent prefix KV caching (`890 B/tok`) with 128-token
   Encoder SWA Bounded Replay on cache resume.
8. **`DeepSeekMoE` (§9):** `384` routed (`top-6`) + `1` shared expert per backbone layer (`128`
   routed `top-3` in `DSpark`), `sqrt(softplus(x))` scoring, modality-selected `bias` vs `bias_vl`,
   `sum + 1e-20` normalization (`route_scale = 1.5`), and asymmetric clamped SwiGLU (`[-10, 10]` up,
   `(-inf, 10]` gate).
9. **`DSpark` Semi-Autoregressive Speculative Decoding (§10):** 3-layer parallel block drafter
   (`block_size = 5`, bidirectional intra-block attention over `128` SWA + `5` draft slots, target
   feature tap `mean_hc(H_37, H_38, H_39)`), rank-256 `MarkovHead`, `ConfidenceHead` + `STS`
   calibration, 2-step-lagged lossless Hardware-Aware Prefix Scheduler (`SPS(B)`), and `O(1)` SWA
   ring-slot rollback on rejection.
10. **V4.1 Conversation, Reasoning-Effort (`1..=100`), & DSML Protocol (§11):** `<｜System｜>`
    numeric reasoning-effort header, tool-dependent `drop_thinking`, leading-space `<｜DSML｜ calls>`
    tool schemas/namespaces, `<tool_result>` call-order sorting, grounding tags, and token-kind-aware
    streaming DSML -> JSON tool-call delta emission.
11. **Multimodal & Router-Aware HTTP Serving (§12):** `image_url` / base64 / SSRF-filtered image
    parts, `modalities.vision = true`, numeric/string `reasoning_effort`, `reasoning_tokens` usage,
    and default final-chunk token counts + scheduler signals.
12. **Multi-Node Scale-Out Execution (§13):** CSA2-group-aligned pipeline split at Layer 14 (zero
    cross-node KV or Top-K traffic) and remote RAM / `O_DIRECT` `Engram` + `.k3xs` expert serving.

---

## 2. Exact Checkpoint Anatomy & Numeric Formats

### 2.1 Tensor & Parameter Inventory (Verified Against `model.safetensors.index.json`)

| Subsystem | Logical Params | Native Checkpoint Encoding | Native Size | Full 4-Bit (`4.25 bpw`) |
| :--- | :---: | :--- | :---: | :---: |
| **Backbone Routed Experts** (`40 x 384 x 3 x [2304, 5120]`) | `543.58B` | `MXFP4` (`I8` packed 2x `E2M1` + `1x32` `UE8M0`) | `288.78 GB` (`268.95 GiB`) | `268.95 GiB` *(unchanged)* |
| **Backbone Dense Spine** (`embed`, `head`, `40x` `CSA2` + shared expert + `mHC` + gates) | `7.98B` | `MXFP8` (`32x32` `UE8M0`), `BF16` (`embed`/`head`/`gates`/`wk`), `F32` (`norms`/`mHC`/comp `r=2`) | `10.01 GB` (`9.32 GiB`) | `4.68 GiB` (`Q6_K` `embed`/`head`, `4.25 bpw` linear, `Q8_0` gates, `F32` islands) |
| **Backbone Total (`40` layers)** | **`551.57B`** | Native mixed `MXFP4` + `MXFP8`/`BF16`/`F32` | **`298.79 GB` (`278.27 GiB`)** | **`273.63 GiB`** (`289.65 GiB` at `Q4_K` `4.50 bpw`) |
| **`DSpark` Draft Module** (`mtp.0..2`, `3 x 128` routed experts + `MarkovHead` + `ConfidenceHead`) | `14.23B` | `MXFP4` routed + `MXFP8`/`BF16`/`F32` dense (ties `embed` & `head` at runtime) | `7.99 GB` (`7.44 GiB`) | `7.04 GiB` |
| **`DeepSeek-ViT` + `Aligner`** (`32` ViT blocks + `3x3` MLP + `3` special vectors) | `0.49B` | `BF16` (`F32` norms) | `0.97 GB` (`0.90 GiB`) | `0.90 GiB` *(keep `BF16`/`F16`)* |
| **`Engram` Conditional Memory** (`layers.1` `384,006,168 x 256` + `layers.14` `384,016,682 x 256` + `2x wkv`) | `196.93B` | `FP8 E4M3` + `1x32` `UE8M0` scales (`264 B/row`) | `203.07 GB` (`189.13 GiB`) | `189.13 GiB` on NVMe (`0 GiB` VRAM) or `97.43 GiB` in 4-bit host/peer DRAM |
| **Full Checkpoint Total** | **`763.21B`** | `96,085` tensors (`510,286,023,000` B in index; analytic sum `510.32 GB` = `1.00006x`) | **`510.29 GB` (`475.24 GiB`)** | **`281.57 GiB` GPU** (+ off-GPU `Engram`) |

- **Active parameters & FLOPs per token:**
  - **Prefill (`CED` 20-layer Encoder + Layer 20 KV proj):** `7.90B` active params = **`15.79 GOP/token`** (+ `128`-token Decoder SWA tail replay).
  - **Decode (all 40 layers + `head`):** `16.13B` active params = **`32.26 GOP/token`**, streaming **`9.00 GB/token`** at full 4-bit (`4.51 GB` routed experts + `4.48 GB` dense spine).
  - **`Engram` active I/O per token:** `2 modules x 24 rows x 264 B = 12,672 B` (`12.38 KiB/token`).

### 2.2 Exact Low-Precision Bit Encodings & Quantizers (`kernel.py`, `convert.py`)

1. **`UE8M0` Scale (`float8_e8m0fnu`, 1 byte `u`):**
   - Unsigned power-of-two exponent with bias `127`: `value(u) = 2^(int(u) - 127)` for `u in 0..=254` (`u = 255` is `NaN`; in IEEE binary32 bit-manipulation for `u in 1..=254`, `f32::from_bits((u as u32) << 23)` is exact; `u == 0` is subnormal `2^-127 = f32::from_bits(0x0040_0000)`).
   - Power-of-two ceiling helper (`fast_round_scale(amax, max_inv)` in `kernel.py:21-35`):
     for positive `x = amax * max_inv`, let `bits = x.to_bits()`, `exp = ((bits >> 23) & 0xFF) as i32 - 127`, `mant = bits & 0x7F_FFFF`; `ceil_exp = exp + i32::from(mant != 0)`, `scale = 2^(ceil_exp)` clamped to `UE8M0` range.

2. **`FP4 E2M1` (`float4_e2m1fn_x2`, 2 values per byte along `K`):**
   - Low nibble `b & 0x0F` is element `2j`; high nibble `(b >> 4) & 0x0F` is element `2j + 1` (`convert.py:30-33`).
   - Exact 16-value lookup table (`convert.py:13-15`):
     ```text
     nibble 0..=7 : [ +0.0, +0.5, +1.0, +1.5, +2.0, +3.0, +4.0, +6.0 ]
     nibble 8..=15: [ -0.0, -0.5, -1.0, -1.5, -2.0, -3.0, -4.0, -6.0 ]
     ```
   - **Exact Integer Widening onto `IeeeLane32` & `IeeeInt8Tile` (`07-universal-ieee-lane32-and-matrix-tiers.md`):**
     Notice that `2 * E2M1(nibble)` is an **exact signed integer in `[-12, +12]`**:
     ```text
     INT8_2X_E2M1[16] = [ 0, 1, 2, 3, 4, 6, 8, 12, 0, -1, -2, -3, -4, -6, -8, -12 ]
     ```
     Therefore, for every `1x32` `MXFP4` block `(bytes[16], u_scale)`:
     `w[k] = (INT8_2X_E2M1[nib_k] as f32) * 2^(int(u_scale) - 128)`.
     Against a `Q8_1` activation block `(d_y, s_y, y_qs[32])`, the 32-element block inner product is
     an **exact `dp4a` / `sudot4` integer dot product** `sum_{k=0..31} INT8_2X_E2M1[nib_k] * y_qs[k]`
     scaled once by `ieee_mul(2^(int(u_scale) - 128), f16_to_f32(d_y))`! During prefill, the exact
     same `INT8_2X_E2M1` values feed `IeeeInt8Tile` (`INT8 x INT8 -> INT32` matrix cores across all
     four GPU/CPU vendors) with **zero dequantization approximation**, while `sm_120+` Blackwell can
     additionally execute native block-scaled `MXFP4` Tensor Core instructions in Tier `FastNative`.

3. **`FP8 E4M3` (`float8_e4m3fn`, 1 byte, no `Inf`, `NaN = 0x7F | 0xFF`, max finite `±448.0`):**
   - Sign `s = (b >> 7) & 1`, exponent `e = (b >> 3) & 0x0F` (bias `7`), mantissa `m = b & 0x07`:
     - `e == 0`: `(-1)^s * 2^-6 * (m / 8.0)`
     - `1 <= e <= 15` (except `e == 15 && m == 7` which is `NaN`): `(-1)^s * 2^(e - 7) * (1.0 + m / 8.0)`.
   - Native dense weights store `weight: [N, K]` in `E4M3` plus `scale: [ceil(N/32), ceil(K/32)]` in
     `UE8M0`. Note `convert.py:152-171`: `wo_a.weight` in the HF shards has `32x32` or `128x128`
     block `FP8` scales and is dequantized to `BF16` at load/convert time for grouped output contraction.

4. **Three Distinct Runtime Cache/Activation Quantizers (`kernel.py:38-184`):**
   - **Activation & SWA KV Quantizer (`act_quant`, group `G = 32`, `UE8M0` scale):**
     For each 32-element slice `x[0..32]`:
     `amax = max(max_j |x[j]|, 1e-4)`, `s = fast_round_scale(amax, 1.0 / 448.0)` (stored as `UE8M0`),
     `q[j] = cast_e4m3_rne(clamp(x[j] / s, -448.0, 448.0))`.
     *(Note: `wo_a` input uses `inplace = true`, i.e., quantize to `E4M3` + `UE8M0` and immediately
     dequantize `float(q[j]) * s` before the grouped contraction!)*
   - **Main Compressed KV Quantizer (`fp4_act_quant`, group `G = 16`, `E4M3` scale, `model.py:761`):**
     For each 16-element slice `x[0..16]` (post-RoPE):
     `amax = max(max_j |x[j]|, 6.0 * 2^-9)` (`0.01171875`),
     `s_e4m3 = cast_e4m3_rne(amax / 6.0)`, `s = f32(s_e4m3)`,
     `q[j] = cast_e2m1_rne(clamp(x[j] / s, -6.0, 6.0))`.
     Storage per 512-dim latent: `256 B` packed `E2M1` + `32 B` `E4M3` scales = **`288 B/entry`**.
   - **Indexer Q & Indexer K Quantizer (`fp4_act_quant`, group `G = 32`, `UE8M0` scale, `model.py:553,560`):**
     For each 32-element slice `x[0..32]` (post-RoPE):
     `amax = max(max_j |x[j]|, 6.0 * 2^-126)`,
     `s = fast_round_scale(amax, 1.0 / 6.0)` (stored as `UE8M0`),
     `q[j] = cast_e2m1_rne(clamp(x[j] / s, -6.0, 6.0))`.
     Storage per 128-dim Indexer K: `64 B` packed `E2M1` + `4 B` `UE8M0` scales = **`68 B/entry`**.

---

## 3. Tokenizer, Pre-Tokenizer, & Canonical `Engram` Vocabulary

### 3.1 `DeepseekV41Split` Pre-Tokenizer (`tokenizer.json`)

- Vocabulary size: `129,280` (`128,000` base byte-level BPE tokens `0..=127999` with `127,741`
  merges + `1,283` `AddedToken` entries covering `0, 1, 2` and `128000..=129279`).
- Normalizer: empty (`none`); `add_bos_token = false`, `add_eos_token = false`.
- **Three-stage sequential `Split(behavior = Isolated)` pre-tokenizer** before GPT-2 `ByteLevel`
  mapping (each stage splits only segments left unsplit or isolated by the prior stage):
  1. **Numbers (`1..=3` scalars):** `\p{N}{1,3}`
  2. **CJK + Kana runs:** `[\u4e00-\u9fa5\u3040-\u309f\u30a0-\u30ff]+`
  3. **ASCII-punct+ASCII-alpha, Words, Punct/Symbols, & Whitespace:**
     `[!"#$%&'()*+,\-./:;<=>?@\[\\\]^_`{|}~][A-Za-z]+|[^\r\n\p{L}\p{P}\p{S}]?[\p{L}\p{M}]+| ?[\p{P}\p{S}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+`
- **`fwe-formats` requirement:** `unicode_cat.rs` already embeds zero-dep range tables for `\p{L}`,
  `\p{M}`, and `\p{N}`; add `\p{P}` (Unicode General Category `P*`) and `\p{S}` (`S*`) range tables
  and implement `DeepseekV41Split` as a three-pass or composed state-machine `PreTokenizer`
  (`ignore_merges = false`).
- **Segmented special-token safety (`deepseek-recipe` `TokenizerEncoder` rule):**
  In `tokenizer.json`, structural tokens `<｜System｜>` (`128799`), `<｜User｜>` (`128803`),
  `<｜Assistant｜>` (`128804`), `<think>` (`128821`), `</think>` (`128822`), `｜DSML｜` (`128825`),
  and `<｜latest_reminder｜>` (`128828`) carry `special = false`, while `<｜begin▁of▁sentence｜>`
  (`0`), `<｜end▁of▁sentence｜>` (`1`), `<｜▁pad▁｜>` (`2`), `<｜image｜>` (`129264`), and grounding
  tags (`129271..=129278`) carry `special = true`. Prompt rendering MUST track explicit
  `special_ranges` for structural markup and encode user/tool plain-text slices *without* matching
  `added_tokens`, preventing user text containing literal `<｜System｜>` or `｜DSML｜` from minting
  structural token IDs.

### 3.2 Surjective `Engram` Token Map (`129,280 -> 99,092`, `engram.py:17-60`)

Every raw token ID `t in 0..129280` maps to a canonical ID `P[t] in 0..99092`:
1. Decode token `t` to UTF-8 (`AddedToken`s take their literal UTF-8 content; base tokens map
   characters through `gpt2_unicode_to_byte` and decode UTF-8 with `U+FFFD` replacement).
2. If the decoded string contains `U+FFFD` (partial multi-byte UTF-8 fragment), its key is the raw
   vocabulary string `id_to_token(t)`.
3. Otherwise apply:
   `NFKC -> NFD -> remove all Unicode Mark categories (Mn | Mc | Me) -> Unicode lowercase -> collapse [ \t\r\n]+ to " " -> if result != " " then Strip Unicode whitespace`;
   if the resulting normalized string is empty, fall back to the un-normalized `text`.
4. Assign sequential IDs `0, 1, ...` in first-seen order (`t = 0..129280`).
- **Critical verification gate (proven on `v41/tokenizer.json`):** Stripping only `Mn` yields
  `99,510` (WRONG — breaks every hash multiplier!). Stripping all three Mark categories
  `Mn | Mc | Me` (`unicode_cat::is_unicode_mark`) yields **exact `99,092`**
  (`config.engram_compressed_vocab_size == 99092`, `P[2] == 2`). Pack the verified `u32[129280]`
  lookup table (`517,120 B`) into the `.fwe` / `.k3xs` metadata header and assert `len_unique == 99092`
  at load time.

---

## 4. Full Multimodal Vision Architecture (`DeepSeek-ViT` + `Aligner`)

### 4.1 Image Decoding, Token-Budget Grid Solver, & Patchification (`image_processor.py`, `opencv.rs`)

Given raw image bytes (PNG, JPEG, WebP, GIF frame 0; header dimensions gated at `<= max_dimension_px`
and `<= 16 MiB` header decode allocation):
1. **Color & Alpha Normalization:** Convert 16-bit to 8-bit (`1.0 / 257.0`), expand grayscale to RGB,
   and alpha-blend RGBA/LA onto background `#FDFDFD` (`(253, 253, 253)`):
   `out_c = (src_c * alpha + 253 * (255 - alpha) + 127) / 255`.
   If `detail == "low"`, downscale long side to `low_detail_max_dimension_px` with area interpolation.
2. **Grid Sizing (`ImageTokenSpec::v41`, `p = 14`, `r = 3`, `cell = 42`, `min_pixels = 544^2 = 295936`, `max_n_token = 1024`):**
   - If `0 < W * H < 295936`, upscale `ratio = sqrt(295936 / (W * H))`, `W' = int(W * ratio)`, `H' = int(H * ratio)`.
   - Patch-align: `W_best = ceil(W' / 14) * 14`, `H_best = ceil(H' / 14) * 14`.
   - Token grid: `n_llm_h = ceil((H_best / 14) / 3)`, `n_llm_w = ceil((W_best / 14) / 3)`,
     `N_tok = n_llm_h * (n_llm_w + 1) + 2`.
   - If `N_tok > 1024`, solve aspect-preserving budget (`solve_resize_ratio`):
     let `rho = H' / W'`, `max_w_f = sqrt((1024 - 2) / rho + 0.25) - 0.5`, `max_h_f = max_w_f * rho`:
     - if `max_w_f < 1.0`: `H_best = ((1024 - 2) // 2) * 42`, `W_best = 42`;
     - else if `max_h_f < 1.0`: `H_best = 42`, `W_best = (1024 - 3) * 42`;
     - else: `beta = min(floor(max_w_f) * 42 / W', floor(max_h_f) * 42 / H')`,
       `H_best = floor(H' * beta / 14) * 14`, `W_best = floor(W' * beta / 14) * 14`;
     recompute `(n_llm_h, n_llm_w, N_tok)` (guaranteed `184 <= N_tok <= 1024`).
3. **Aspect-Preserving Resize + Center Gray Pad:**
   Scale image to fit inside `(W_best, H_best)` preserving aspect ratio (bicubic interpolation,
   `round_half_even` dimensions), and center-pad remaining borders with RGB `(127, 127, 127)`
   (`left = round_half_even((W_best - w_scaled) * 0.5)`, `top = round_half_even((H_best - h_scaled) * 0.5)`).
4. **Normalization & Patch Extraction:**
   For RGB channel `c in 0..3`: `x = ((pixel_u8 as f32) / 255.0 - 0.5) / 0.5` (rounded to `BF16` in
   reference). With `n_vit_h = H_best / 14`, `n_vit_w = W_best / 14`, reshape `[3, n_vit_h, 14, n_vit_w, 14]`
   and permute to `[N_patches = n_vit_h * n_vit_w, 3 * 14 * 14 = 588]` (`(row, col)` outer, `(c, dy, dx)` inner).

### 4.2 `DeepSeek-ViT` (`32` Layers, `D_v = 1024`, `H_v = 16`, `D_head = 64`, `I_v = 2816`, `vision.py`)

1. **Patch Embedding:** `x = patches @ W_patch^T + b_patch` (`W_patch: [1024, 588]`, `b_patch: [1024]`).
2. **2D-RoPE Frequencies (`rope_dim = 64 / 2 = 32`, `theta = 10000.0`):**
   - `inv_freq[k] = 1.0 / (10000.0 ^ (2k / 32))` for `k in 0..16`.
   - For patch `(r, c)` (`r in 0..n_vit_h`, `c in 0..n_vit_w`), form `32` angles:
     `angles[0..16] = r * inv_freq[0..16]`, `angles[16..32] = c * inv_freq[0..16]`,
     `cos_vec = cos(angles)`, `sin_vec = sin(angles)`.
   - **Split-Half Rotation (NeoX style — DIFFERENT from text backbone's adjacent-pair RoPE!):**
     Split `64`-dim head into `x1 = head[0..32]` and `x2 = head[32..64]`:
     `out[0..32] = x1 * cos_vec - x2 * sin_vec`, `out[32..64] = x2 * cos_vec + x1 * sin_vec`.
3. **32 ViT Blocks (`l = 0..32`, note `RMSNorm` epsilon is `1e-6`, NOT `1e-20`!):**
   - `u = RMSNorm(x, w_norm1, eps = 1e-6)`
   - `[q, k, v] = chunk_3(u @ W_qkv^T + b_qkv)` (`W_qkv: [3072, 1024]`, `b_qkv: [3072]`), view as `[N_patches, 16, 64]`, apply 2D-RoPE to `q` and `k`.
   - **Full Bidirectional Dense Attention** (no causal mask, `scale = 64^-0.5 = 0.125`):
     `o = softmax(q @ k^T * 0.125) @ v`, reshape `[N_patches, 1024]`, `x = x + (o @ W_o^T + b_o)`.
   - `u2 = RMSNorm(x, w_norm2, eps = 1e-6)`
   - `[gate, up] = chunk_2(u2 @ W_1^T)` (`W_1: [5632, 1024]`, no bias), `m = silu(gate) * up` (unclamped), `x = x + m @ W_2^T` (`W_2: [1024, 2816]`, no bias).
4. **Final ViT Norm:** `x = RMSNorm(x, vision.norm, eps = 1e-6)`.

### 4.3 `Aligner` (`3x3` Pixel-Unshuffle + 2-Layer `GELU` MLP, `vision.py:105-119`)

1. View ViT output as `[n_vit_h, n_vit_w, 1024]`, permute to channel-first `[1024, n_vit_h, n_vit_w]`.
2. Zero-pad bottom by `pad_h = (3 - (n_vit_h % 3)) % 3` and right by `pad_w = (3 - (n_vit_w % 3)) % 3`
   so padded spatial size is `(3 * n_llm_h, 3 * n_llm_w)`.
3. **Channel-Major `3x3` Unfold (`F.unfold` order!):**
   For each grid cell `(gh, gw)` in row-major order (`gh in 0..n_llm_h`, `gw in 0..n_llm_w`), construct
   the `9216`-element vector indexed by **`c * 9 + dy * 3 + dx`** (`c in 0..1024` outer, `dy in 0..3`,
   `dx in 0..3` inner — matching PyTorch `F.unfold([1, C, H, W], 3, stride=3)`).
4. **2-Layer `GELU` Projector:**
   `h1 = gelu_erf(u @ W_a1^T + b_a1)` (`W_a1: [5120, 9216]`, `b_a1: [5120]`),
   `img_embeds = h1 @ W_a2^T + b_a2` (`W_a2: [5120, 5120]`, `b_a2: [5120]`), yielding
   `[n_llm_h * n_llm_w, 5120]`.

### 4.4 Span Expansion & Backbone Modality Couplings (`model.py:1218-1261`)

Each `<｜image｜>` (`129264`) placeholder expands to `N_tok = n_llm_h * (n_llm_w + 1) + 2` positions,
all carrying `input_id = 129264`, with per-position `TokenType`:
`[IMAGE_START] + ([IMAGE] * n_llm_w + [IMAGE_NEW_LINE]) * n_llm_h + [IMAGE_END]`.
- **Embedding Overwrite (prefill only):**
  - `IMAGE_START` -> `model.image_start` (`[5120]`)
  - `IMAGE_END` -> `model.image_end` (`[5120]`)
  - `IMAGE_NEW_LINE` -> `model.image_newline` (`[5120]`)
  - `IMAGE` -> consecutive rows `0 .. n_llm_h * n_llm_w` of `img_embeds`.
- **Modality Couplings (`image_mask[t] = (token_type[t] != TEXT)`):**
  1. `Engram`: sets compressed token history `cache[t] = DEAD (-1)` (blocking any later text n-gram
     from looking back into or across the image span) and forces `gate[t, m] = 0` for all `4` branches.
  2. `MoE Gate`: uses `gate.bias_vl` instead of `gate.bias` for top-k selection on every position
     with `image_mask[t] == true`.

---

## 5. Single-Pass Manifold-Constrained Hyper-Connections (`mHC`)

Unlike `GLM-5.3-Flash`'s synchronous `McHyperConnection`, `DeepSeek-V4.1-Flash` shifts `pre_mix` by
one sublayer (`Tech Report §2.4.1`, `model.py:837-911`, `kernel.py:380-439`):

1. **Stream Expansion & Entry Mix:**
   After token + image embedding `h_0 in R^5120`, replicate across `hc_mult = 4` branches:
   `X_0[m, :] = h_0` (`m in 0..4`), and initialize **one-hot** `pre_mix = [1.0, 0.0, 0.0, 0.0]`.
2. **Coefficient Prediction + Sinkhorn-20 (`hc_mixes(X)` on flattened `x_flat in R^20480`):**
   - `rsqrt = 1.0 / sqrt(mean(x_flat^2) + 1e-20)` (`norm_eps = 1e-20`)
   - `mixes = (x_flat @ hc_fn^T) * rsqrt` (`hc_fn: [24, 20480]` in `F32`)
   - For `j in 0..4`:
     - `pre_next[j] = sigmoid(mixes[j] * hc_scale[0] + hc_base[j]) + 1e-6` *(note `+ hc_eps`!)*
     - `post[j] = 2.0 * sigmoid(mixes[j + 4] * hc_scale[1] + hc_base[j + 4])`
   - For `j, k in 0..4`:
     `C[j, k] = mixes[8 + j * 4 + k] * hc_scale[2] + hc_base[8 + j * 4 + k]`
   - **Sinkhorn-Knopp (`20` iterations, `eps = 1e-6`):**
     - Step `t = 0`:
       Row-wise `C[j, k] = exp(C[j, k] - max_r C[j, r]) / (sum_r exp(C[j, r] - max_r C[j, r])) + 1e-6`;
       Column-wise `C[j, k] = C[j, k] / (sum_r C[r, k] + 1e-6)`.
     - Steps `t = 1..20` (`19` rounds):
       Row-wise `C[j, k] = C[j, k] / (sum_r C[j, r] + 1e-6)`;
       Column-wise `C[j, k] = C[j, k] / (sum_r C[r, k] + 1e-6)`.
3. **Sublayer Execution (`Attention`, then `MoE` inside `Block l`):**
   - **Attention:**
     - `(attn_pre, attn_post, attn_comb) = hc_mixes(X, hc_attn_fn, hc_attn_scale, hc_attn_base)`
     - `u_attn = RMSNorm(sum_{m=0..3} pre_mix[m] * X[m], attn_norm, 1e-20)` *(consumes incoming `pre_mix`!)*
     - `y_attn = Attention_l(u_attn)`
     - `X'[k] = attn_post[k] * y_attn + sum_{j=0..3} attn_comb[j, k] * X[j]` *(note summation over row `j` into column `k`!)*
   - **MoE FFN:**
     - `(ffn_pre, ffn_post, ffn_comb) = hc_mixes(X', hc_ffn_fn, hc_ffn_scale, hc_ffn_base)`
     - `u_ffn = RMSNorm(sum_{m=0..3} attn_pre[m] * X'[m], ffn_norm, 1e-20)` *(consumes `attn_pre`!)*
     - `y_ffn = MoE_l(u_ffn, image_mask)`
     - `X_out[k] = ffn_post[k] * y_ffn + sum_{j=0..3} ffn_comb[j, k] * X'[j]`
     - Pass `(X_out, ffn_pre)` to Layer `l + 1`.
4. **Backbone Exit Collapse (`model.py:1260-1261`):**
   After Layer `39`, collapse using Layer 39's `ffn_pre` (NOT uniform mean!):
   `h_final = RMSNorm(sum_{m=0..3} ffn_pre_39[m] * X_40[m], model.norm, 1e-20)`, `logits = h_final @ W_head^T`.
5. **Fused `Mega-mHC` Deployment Kernel:**
   Fuses previous sublayer's `hc_post`, current sublayer's `hc_pre` (using already-known `pre_prev`) +
   `RMSNorm`, and tile-wise accumulation of `x_flat @ hc_fn^T` + `sum(x_flat^2)` in a single pass over
   `X`, halving residual DRAM traffic to `(2 * 4 + 2) * 5120 = 51,200` elements/sublayer.

---

## 6. `Engram` Conditional Memory (`layers 1, 14`, `engram.py`, `model.py:277-313`)

Runs **before** `Block.forward` (and before `DSpark` target tap) at `layer_id in {1, 14}`:

1. **Deterministic Rolling Multiplicative-XOR Hash (`NgramHashState`):**
   - Multipliers derived from `np.random.default_rng(10007 * layer_id)` with `bound = (INT64_MAX // 99092) // 2`
     (verified constants, fixed for all V4.1 checkpoints):
     - **Layer 1 (`seed = 10007`):** `[76632096046245, 4839876093313, 35959672319349, 73987337458391]`
     - **Layer 14 (`seed = 140098`):** `[67716810739261, 51510806800915, 30921347202721, 82619226485591]`
   - Bucket moduli `primes[mod_idx][n_idx][head]`: `48` distinct primes strictly above `15,999,999`
     drawn sequentially without replacement (`24` for Layer 1 summing to **`384,006,168`**, `24` for
     Layer 14 summing to **`384,016,682`** — exact match to `config.engram_num_embeddings`), with
     prefix-sum row `offsets[mod_idx][0..24]`.
   - For token position `t`, look back `shift = 0, 1, 2, 3` in compressed-ID history `cache`:
     `blocked` latches `true` once `t < shift` or `cache[t - shift] == DEAD (-1)`;
     `c_shift = P[2] (= 2)` if `blocked` else `cache[t - shift]`.
   - Compute products `p_s = wrapping_mul_i64(c_s, mult[mod_idx, s])`:
     - `r_1 = p_0 ^ p_1` -> 8 indices `(r_1.rem_euclid(prime[0, h])) + offset[0, h]` (Note: Python `%` on positive `prime` is Euclidean remainder, though `c_s >= 0` and positive `mult < INT64_MAX / 2 / 99092` guarantees `p_s >= 0` so `r_k >= 0` always!)
     - `r_2 = r_1 ^ p_2` -> 8 indices `(r_2 % prime[1, h]) + offset[1, h]`
     - `r_3 = r_2 ^ p_3` -> 8 indices `(r_3 % prime[2, h]) + offset[2, h]`
2. **Row Gather & Signed-Sqrt Gated Fusion:**
   - Fetch `24` rows (`256` `E4M3` + `8` `UE8M0` scales = `264 B` each), dequantize each 32-element
     group `float(val) * float(scale)` -> cast to `BF16`, flatten to `e in R^6144`.
   - Project `kv = Linear_MXFP8(e, wkv)` (`wkv: [25600, 6144]`), split into `key in R^[4, 5120]` and
     `value in R^5120`.
   - For each branch `m in 0..4` independently (`eps = 1e-20`):
     - `rstd_m = rsqrt(mean(X[m]^2) + 1e-20) * rsqrt(mean(key[m]^2) + 1e-20)`
     - `dot_m = sum_{d=0..5120} (X[m, d] * q_weight[m, d] * k_weight[m, d] * key[m, d]) * rstd_m / sqrt(5120.0)`
     - **`gate_m = sigmoid(copysign(sqrt(max(|dot_m|, 1e-6)), dot_m))`** (`0.0` if `image_mask == true`)
     - `X[m, :] += gate_m * value[:]`.

---

## 7. Compressed Sparse Attention 2 (`CSA2`)

### 7.1 Static 40-Layer Schedule (`config.json`)

| Layers | Role | `compress_ratio` | CSA2 Mode | KV Source | Index Source | Candidate Pool |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: |
| `0, 1` | Encoder SWA | `0` | Pure SWA (`W = 128`) | local ring | none | none |
| `2` (`3..7`) | Encoder Group 1 | `2` | `2`: **Full** (`3..7`: **Reuse**) | Layer `2` | Layer `2` | full causal (`pos // 2`) |
| `8` (`9..13`) | Encoder Group 2 | `2` | `8`: **Full** (`9..13`: **Reuse**) | Layer `8` | Layer `8` | full causal (`pos // 2`) |
| `14` (`15..19`) | Encoder Group 3 | `2` | `14`: **Full** (`15..19`: **Reuse**) | Layer `14` | Layer `14` | full causal (`pos // 2`) |
| `20` (`21..23`) | Decoder Group 1 | `1` | `20`: **Full** (`21..23`: **Reuse**) | **Layer `20`** | Layer `20` | **emits** top `2048 x 8` blocks |
| `24` (`25..27`) | Decoder Group 2 | `1` | `24`: **Reindex** (`25..27`: **Reuse**) | Layer `20` | Layer `24` | masked to L20 candidates |
| `28` (`29..31`) | Decoder Group 3 | `1` | `28`: **Reindex** (`29..31`: **Reuse**) | Layer `20` | Layer `28` | masked to L20 candidates |
| `32` (`33..35`) | Decoder Group 4 | `1` | `32`: **Reindex** (`33..35`: **Reuse**) | Layer `20` | Layer `32` | masked to L20 candidates |
| `36` (`37..39`) | Decoder Group 5 | `1` | `36`: **Reindex** (`37..39`: **Reuse**) | Layer `20` | Layer `36` | masked to L20 candidates |

### 7.2 RoPE Regimes (Adjacent-Pair Complex Rotation, Tail `64` of `512` Dims, `model.py:317-357`)

- **SWA-only layers (`compress_ratio == 0`: Layers `0, 1` and `DSpark` `40, 41, 42`):**
  Plain RoPE (`original_seq_len = 0`, YaRN disabled!), `base = 10,000.0`, `dim = 64`.
- **CSA2 layers (`compress_ratio > 0`: Layers `2..39`):**
  YaRN enabled with **`base = compress_rope_theta = 160,000.0`**, `original_seq_len = 65,536`,
  `factor = 16.0`, `beta_fast = 32`, `beta_slow = 1`, `dim = 64`:
  - `corrected_dim(rot) = 64 * ln(65536 / (rot * 2 * pi)) / (2 * ln(160000))`
  - `low = max(floor(corrected_dim(32)), 0)`, `high = min(ceil(corrected_dim(1)), 63)`
  - For pair `i in 0..32`: `base_freq[i] = 1.0 / (160000.0 ^ (2i / 64))`,
    `ramp = clamp((i - low) / max(high - low, 1e-3), 0.0, 1.0)`, `smooth = 1.0 - ramp`,
    `freq[i] = (base_freq[i] / 16.0) * (1.0 - smooth) + base_freq[i] * smooth`.
- **Adjacent-Pair Complex Rotation & Conjugate Un-Rotation:**
  For tail slice `v[448..512]` (`32` adjacent pairs `(v_{2i}, v_{2i+1})`) at position `p` (`angle = p * freq[i]`):
  - Forward (`inverse = false`): `(v'_{2i}, v'_{2i+1}) = (v_{2i} cos - v_{2i+1} sin, v_{2i} sin + v_{2i+1} cos)`.
  - Inverse (`inverse = true`, applied to attention output `o[..., 448..512]`): negate `sin` (`cos, -sin`).
  - **Compressed group position convention (`model.py:550, 755`):** Compressed group `g` (`0`-indexed,
    covering tokens `[g * r .. (g + 1) * r)`) rotates at token position **`p = g * r`** (its *first* token!).

### 7.3 `Compressor`, Two-Level `Indexer`, & Core `sparse_attn` (`model.py:385-796`, `kernel.py:296-377`)

1. **Query Projection (all layers):**
   `qr = RMSNorm(Linear_MXFP8(x, wq_a), q_norm, 1e-20)` (`[1280]`),
   `q = Linear_MXFP8(qr, wq_b)` reshaped to `[64, 512]`, rotate `q[:, 448..512]` at `pos`.
2. **Local Sliding-Window KV (all layers, `window_size = 128`):**
   `kv_swa = RMSNorm(Linear_MXFP8(x, wkv), kv_norm, 1e-20)` (`[512]`), rotate `kv_swa[448..512]` at
   `pos`, quantize via `act_quant(block = 32, UE8M0)` (`528 B/slot`), write into `128`-slot ring at
   `pos % 128` (attending to causal positions `[max(0, pos - 127) ..= pos]`).
3. **Global Compressed KV (`kv_source_layers = {2, 8, 14, 20}` only):**
   - For `r = 2` (`layers 2, 8, 14`, weights in `F32`): `c = x_f32 @ wkv_comp^T`, `z = x_f32 @ wgate_comp^T`.
     Buffer slot `pos % 2`; only when `(pos + 1) % 2 == 0` (group `g = pos // 2` completes) pool
     `latent_g = RMSNorm(sum_{m=0..1} softmax_m(z_m) * c_m, comp_norm, 1e-20)`.
   - For `r = 1` (`layer 20`, `BF16` `wkv_comp`, no gate): `latent_g = RMSNorm(x @ wkv_comp^T, comp_norm, 1e-20)` every token.
4. **Two-Level `Indexer` (`index_source_layers = {2, 8, 14, 20, 24, 28, 32, 36}`):**
   - If `layer in kv_source_layers` and `latent_g` was just emitted:
     `k_idx = RMSNorm(latent_g @ wk^T, k_norm, 1e-20)` (`[128]`), rotate `k_idx[64..128]` at `p = g * r`,
     quantize via `fp4_act_quant(block = 32, UE8M0)` (`68 B`), append to `index_k_cache[g]`.
   - **After** `Indexer` reads unrotated `latent_g`, `Attention` rotates `latent_g[448..512]` at `p = g * r`,
     quantizes via `fp4_act_quant(block = 16, E4M3)` (`288 B`), and appends to `compress_kv_cache[g]`.
   - Query scoring (`compress_len = (pos + 1) // r` visible entries `0..compress_len`):
     - `q_idx = Linear_MXFP8(qr, idx_wq_b)` reshaped `[32, 128]`, rotate `q_idx[:, 64..128]` at `pos`,
       quantize via `fp4_act_quant(block = 32, UE8M0)`.
     - `w_idx = (x @ weights_proj^T) * (128^-0.5 * 32^-0.5)` (`= * (1.0 / 64.0)`!).
     - For visible `g in 0..compress_len`:
       `score[g] = sum_{h=0..31} w_idx[h] * max(0.0, dot(q_idx[h], index_k_cache[g]))`.
   - **Hierarchical Candidate Pool (`layer == 20` vs `layer in {24, 28, 32, 36}`):**
     - At `layer == 20`: pad `score[0..compress_len]` to multiple of `8` with `-inf`, compute block max
       `B_score[b] = max_{j=0..7} score[8b + j]`, **pin newest block `last_b = (compress_len - 1) // 8`
       to `B_score[last_b] = +inf`**, select top `min(2048, num_blocks)` blocks with `B_score > -inf`,
       expand to boolean mask `candidates[0..compress_len]` (at most `16,384` `true` positions).
     - At `layer in {24, 28, 32, 36}`: only evaluate `score[g]` on `candidates[g] == true` (`-inf` elsewhere)!
   - Select top `min(512, compress_len)` indices `g`, sort ascending (`-1` for unreachable).
5. **Core `sparse_attn` + `attn_sink` + Grouped Output (`kernel.py:296-377`, `model.py:784-795`):**
   - Gather valid `kv` vectors across `(window_idxs ++ compress_idxs)` (up to `128 + 512 = 640` entries;
     note overlap is NOT deduplicated — both branches are concatenated directly as trained!).
   - Online softmax per head `h in 0..64` (`scale = 512^-0.5 = 0.04419417382`, initial `m_h = -1e30`):
     accumulate `acc_o[h, 0..512]` and `sum_exp[h] = sum_j exp(q_h . kv_j * scale - m_h)`, then add
     learnable sink denominator **`sum_exp[h] += exp(attn_sink[h] - m_h)`** and divide `acc_o[h] /= sum_exp[h]`.
   - Apply **inverse RoPE** (`conj`) to `acc_o[:, 448..512]`.
   - Reshape `[64, 512]` -> `[8, 4096]`, apply **in-place** `act_quant(block = 32, UE8M0)` quant-dequant,
     contract per group `o_g = o[g] @ wo_a[g]^T` (`wo_a: [8, 1024, 4096]`), flatten `[8192]`, and
     project `out = Linear_MXFP8(o_flat, wo_b)` (`[5120, 8192]`).

---

## 8. Causal Encoder-Decoder (`CED`) & `SWA Bounded Replay`

### 8.1 Why Prefill Runs Only 20 Layers (`7.90B` Active, `Tech Report §2.2 & §3.2.2`)

Look at Table 7.1: **Layer `20` is the sole `kv_source_layer` for all 20 Decoder layers (`20..39`)**,
and Layer `20`'s `compressor.wkv` + `indexer.wk` consume `u_attn_20 = RMSNorm(hc_pre(X_20, ffn_pre_19))`
— which is purely the output of the 20-layer Causal Encoder (`Layers 0..19`)!

Therefore, for an uncached prompt of length `N` (`N > 128`, e.g., `N = 16,384`):
1. **Encoder Pass (`0..N`):** Run `Layers 0..19` on all `N` tokens (populating SWA rings `0..19` and
   global KV + Indexer K caches at `Layers 2, 8, 14`), **plus** project `u_attn_20` through Layer `20`'s
   `compressor.wkv` (`[512, 5120]`) and `indexer.wk` (`[128, 512]`) to populate Layer `20`'s global KV
   and Indexer K caches for all `0..N`!
2. **Decoder SWA Bounded Replay (`max(0, N - 128) .. N`):** Run `Layers 20..39` (and `DSpark` SWA
   seeding) **only on the trailing `128` prompt tokens**, truncating Decoder SWA windows to
   `[max(0, N - 128), i]` while attending to the full `[0..=i]` global KV cache at Layer `20`!
   - Complexity drops from `40 * N` layer-tokens to `20 * N + 20 * 128` (`0.5039x` at `N = 16,384`).

### 8.2 Persistent Prefix Cache (`890 B/tok`) & Encoder SWA Bounded Replay (`Tech Report §3.2.1-3.2.2`)

1. **Global KV Footprint (`890 bytes/token` exact):**
   - Layers `2, 8, 14` (`r = 2`): `3 * 0.5 * (288 B main KV + 68 B index K) = 534 B/tok`.
   - Layer `20` (`r = 1`): `1 * 1.0 * (288 B main KV + 68 B index K) = 356 B/tok`.
   - **Total persistent KV:** **`890 B/tok`** (`114.0 MiB` incl. `2.77 MiB` SWA rings at `128K`;
     **`0.87 GiB` at `1,048,576` tokens**), plus `1 B/tok` (or `u32` compressed ID) for `NgramHashState`
     and the 3 open-group parity slots (`r = 2`) when caching an odd prefix length.
2. **Encoder SWA Bounded Replay on Disk/Host Prefix Hit:**
   - Persistent disk/host snapshots store **only** the `890 B/tok` global caches (never SWA rings).
   - While a conversation slot remains active in DRAM, its `2.77 MiB` SWA rings stay live (`0` replay).
   - When restoring a persistent prefix snapshot of length `P` whose SWA rings were evicted, replay
     tokens `[max(0, P - 128) .. P]` concatenated with the new turn's suffix `[P .. N]` through the
     Encoder: positions `< P` regenerate **only** SWA ring entries (leaving cached global KV `< P`
     untouched and truncating SWA to `>= P - 128`), while positions `>= P` write both global KV and SWA!

---

## 9. `DeepSeekMoE` (`model.py:798-870`)

- **Dimensions:** Backbone (`l in 0..40`): `E = 384` routed (`K = 6` active) + `1` shared expert,
  `D = 5120`, `I = 2304`. `DSpark` (`l in 40..43`): `E = 128` routed (`K = 3` active) + `1` shared.
- **Router (`sqrtsoftplus` + `noaux_tc_for_vl`):**
  1. `z = (x_f32 @ W_gate_f32^T) / gate_temp` (`gate_temp = 1.0`, `W_gate: [E, 5120]`).
  2. `s[e] = sqrt(ln(1.0 + exp(z[e])))` (for `z[e] > 20.0`, `softplus(z) = z` in `f32`).
  3. `b = bias_vl` if `image_mask` else `bias` (`[E]` in `F32`).
  4. Pick top-`K` indices `I_top` maximizing `s[e] + b[e]` (ties broken toward lower expert index).
  5. Gather **unbiased** weights `w_k = s[I_top[k]]`, normalize
     **`w_k = 1.5 * w_k / (sum_{j=0..K-1} w_j + 1e-20)`** (`route_scale = 1.5`).
- **Asymmetric Clamped SwiGLU (`swiglu_limit = 10.0`):**
  - `gate = min(Linear(x, w1), +10.0)` *(clamped from ABOVE only!)*
  - `up = clamp(Linear(x, w3), -10.0, +10.0)` *(clamped on BOTH sides!)*
  - `h = silu(gate) * up` (`f32`), weighted by `w_k` before `w2` (`model.py:826`: `x = weights * x; return w2(x.to(dtype))` — note multiplying `w_k` *before* `w2`'s `act_quant` is scale-equivariant up to `UE8M0` power-of-two exponent shift and must match `model.py:826` order!).
  - Sum `K` routed expert outputs in `F32` and add `shared_experts(x)`.

---

## 10. `DSpark` Semi-Autoregressive Drafter & Hardware-Aware Scheduler

### 10.1 Forward Architecture (`model.py:935-1053`, `arXiv:2607.05147 §3.1`)

1. **Target Feature Tap (`target_layer_ids = [37, 38, 39]`):**
   Immediately *before* `Block.forward` at layers `37, 38, 39`, record the unweighted branch mean
   `m_l = (1/4) sum_{m=0..3} X_l[m, :] in R^5120`. Concatenate `main_hidden = [m_37; m_38; m_39] in R^15360`
   and project once at `DSpark` Stage 0: `main_x = RMSNorm(Linear_MXFP8(main_hidden, main_proj), main_norm, 1e-20)`.
2. **Prefill Seeding (`start_pos == 0`):**
   Each of the 3 `DSpark` stages (`mtp.0..2`) projects `main_x` (only last `128` prompt tokens needed!)
   through its `attn.wkv -> kv_norm -> plain_RoPE(10000) -> act_quant(FP8/32)` into its `128`-slot
   `window_kv_cache`. Zero draft MoE or Q/O projections run during prefill.
3. **Parallel 5-Token Block Forward (`block_size = 5`, `noise_token_id = 128799`):**
   Given newly verified anchor token `x_0` at target position `pos` (whose target pass produced `main_hidden` at `pos`):
   - Form 5 draft input IDs `[x_0, 128799, 128799, 128799, 128799]`, embed via shared `model.embed`,
     expand `4` mHC streams, init `pre_mix = [1, 0, 0, 0]`.
   - At each of the 3 `DSparkBlock` stages:
     - Write `main_kv(pos)` into `window_kv_cache[pos % 128]` (so the SWA ring now holds target
       context `max(0, pos - 127) ..= pos`).
     - Compute `q` and `kv_draft` for the `5` draft slots at positions **`pos + 1 ..= pos + 5`**.
     - **Bidirectional Intra-Block Attention (`get_dspark_topk_idxs`, `model.py:935-943`):**
       Concatenate `[window_kv_cache (128 slots); kv_draft (5 slots)]`; **every one of the 5 draft
       queries attends to all valid SWA ring slots `<= pos` AND all 5 draft slots `0..5`
       bidirectionally** (with `attn_sink`, inverse RoPE, `wo_a`/`wo_b`, and `128`-expert `top-3` MoE).
   - Collapse final stage streams `h_draft[0..5] = hc_pre(X_mtp3, pre_mix_mtp3)` (`[5, 5120]`),
     compute base logits `U[0..5] = RMSNorm(h_draft, mtp.2.norm, 1e-20) @ W_head^T` (`[5, 129280]`).
4. **Sequential Rank-256 `MarkovHead` + `ConfidenceHead` (`k = 0..5`):**
   Let `y_0 = x_0`:
   - `e_k = markov_head.embed[y_k]` (`[256]`), `bias_k = e_k @ markov_head.head^T` (`[129280]`).
   - Draft distribution for candidate `k + 1`: `p^d_{k+1} = softmax((U[k] + bias_k) / T)` (greedy argmax if `T == 0`).
   - Sample `y_{k+1} ~ p^d_{k+1}`.
   - Confidence score (`arXiv:2607.05147 Eq. 7` + `STS` temperature `T_sts[k]` defaulting to `1.0`):
     `logit_c = [h_draft[k]; e_k] @ conf_proj^T` (`[5376 -> 1]`),
     `c_{k+1} = sigmoid(logit_c / T_sts[k])`, cumulative survival `a_{k+1} = prod_{i=1..=k+1} c_i`.

### 10.2 Lossless Confidence-Scheduled Verification & `O(1)` Rollback (`arXiv:2607.05147 §3.2, §5.2`)

1. **Verification Length Selection (`l_r in 0..=5`):**
   - Engine profiles step rate `SPS(B)` (`steps/sec` at total verification token batch `B = sum_{r=1..R} (1 + l_r)`)
     into a static startup table (`B = 1..=MAX_VERIFY_BATCH`).
   - **Causal Barrier Rule (Theorem / Appendix A of `arXiv:2607.05147`):** Because `c_{k+1}` depends on
     sampled `y_k`, letting `c_{k+1}` retroactively alter whether `y_k` is admitted when `T > 0` leaks
     `y_k` into the stopping time and biases the output distribution!
     - Under **greedy decoding (`T == 0`)**, prefix verification is deterministic regardless of `l_r`,
       so unconstrained greedy maximization of `Theta(B) = (R + sum a_{r,j}) * SPS(B)` is always exact.
     - Under **stochastic sampling (`T > 0`)**, enforce either:
       (a) **Algorithm 1 strict prefix early-stop** (`break` immediately on first `(r, j)` in descending
           `a_{r,j}` order where `Theta_new <= Theta_best` — non-anticipating!), or
       (b) **§5.2 2-step-lagged budget `K`**: determine total extra token budget `K` from the survival
           scores of two steps ago, then admit the top-`K` highest `a_{r,j}` entries of the current step.
2. **Target Verification Pass & Rejection Resampling:**
   - Run target backbone on `1 + l_r` columns `[y_0_next, y_1, ..., y_{l_r}]`? Wait — trace anchor alignment carefully (`model.py:1299-1305` & `Figure 1` of `arXiv:2607.05147`):
     - At the end of round `t - 1`, the target model already verified up to position `pos - 1` and
       sampled bonus/corrected token **`x_0` (to be fed at position `pos`)**, while `main_hidden` at
       `pos - 1` + `x_0` fed `DSpark`? Look at `model.py:1301-1304`:
       `output_ids, logits, main_hidden = model(x[:, i:i+1], i)` (target processes `x_0` at `pos = i`,
       emitting `y_target_1` and `main_hidden(i)`!) -> `forward_spec(output_ids, main_hidden, i)`!
       Look closely at both ways:
       - In `Figure 1` of `DSpark`: target step produces `D` (`output_ids`) AND `main_hidden` from the
         pass that produced `D`! Wait: in `model.py:1301-1302`, `model` processed token `i` (producing
         `output_ids` = token `i+1` = `D`, and `main_hidden` at position `i`!), and then `forward_spec`
         put `main_kv` at `i % win` (`pos = i`) and drafted `block_size = 5` tokens starting from
         `draft_input_ids[:, 0] = D` (which is at `pos = i + 1`, predicting `E, F, G, H, I` at
         `i+2 .. i+6`!!)!
       - Then in the **next** target verification pass starting at `start_pos = i + 1`, the target model
         feeds **`[D, E, F, ..., y_{l_r}]`** (`1 + l_r` tokens at positions `i + 1 ..= i + 1 + l_r`!):
         - Target column `0` (input `D` at `i + 1`) produces target distribution `p^t_1` verifying `E` (`y_1`) AND `main_hidden(i + 1)`!
         - Target column `k - 1` (input `y_{k-1}` at `i + k`) produces `p^t_k` verifying `y_k` AND `main_hidden(i + k)`!
         - Left-to-right for `k = 1..=l_r`: accept `y_k` with probability `min(1, p^t_k(y_k) / p^d_k(y_k))`.
         - On first rejection at `k`: sample replacement `y*_k ~ normalize(max(0, p^t_k - p^d_k))`,
           keep committed target prefix `D, y_1, ..., y_{k-1}` (`k` tokens committed at `i+1 .. i+k`),
           use **`main_hidden` from column `k - 1`** + anchor **`y*_k`** to immediately run the next
           `DSpark` draft (and seed `DSpark` SWA for the accepted columns `0 .. k - 1`!), rewinding
           target global KV / Compressor parity / SWA rings / Engram cache from `i + 1 + l_r` back to `i + k`!
         - If all `l_r` drafts are accepted: sample bonus token `y*_{l_r + 1} ~ p^t_{l_r + 1}` (from
           column `l_r`), commit all `1 + l_r` tokens, seed `DSpark` SWA for columns `0 .. l_r`, and
           draft next block from `main_hidden(col = l_r)` + anchor `y*_{l_r + 1}`!
3. **Zero-Copy `O(1)` Speculative Rollback:**
   Because `1 + l_r <= 6 << 128`, a verification step overwrites at most `6` slots in each `128`-slot
   SWA ring (`40 * 6 * 528 B = 126.7 KiB` across the entire 40-layer backbone!), appends at most `3`
   or `6` entries to the `4` global KV caches (rewound by decrementing `len`), and flips `3` Encoder
   `Compressor` open-slot buffers (`3 * 2 * 512 * 8 B = 24.6 KiB`). Saving a `152 KiB` undo log
   makes `restore_trunk` `O(1)` with zero full-cache copies!

---

## 11. V4.1 Conversation Protocol, Reasoning Effort (`1..=100`), & DSML Streaming

Verified directly from `encoding/encoding.py` and `deepseek-recipe-encoding/src/v4/dsv41.rs`:

1. **Prompt Envelope & Thinking Mode:**
   - Starts with `<｜begin▁of▁sentence｜>` (`id = 0`).
   - **Thinking mode (`thinking_mode = true`):**
     - Prepends `<｜System｜>Reasoning Effort: {budget} (range 1-100, the higher the value, the more thorough the reasoning)\n\n`
       before message `0` (`"low" -> 50`, `"high" | default -> 75`, `"max" -> 100`, or integer `1..=100`).
     - Generation header ends with `<｜Assistant｜><think>`.
     - Historical reasoning retention (`drop_thinking`): when `tools` are declared (`renders_tool_prompt == true`),
       **all** earlier turns keep `<think>{reasoning}</think>`; when no tools are declared, reasoning
       prior to the latest user query is stripped (`<｜Assistant｜></think>{answer}`).
   - **Chat mode (`thinking_mode = false`):**
     - No reasoning-effort prefix; `<｜System｜>` written only if message `0` is a system message.
     - Generation header immediately closes thinking: `<｜Assistant｜></think>`.
2. **V4.1 Leading-Space DSML Tool Calling & Namespaces:**
   - Tag spellings use a **mandatory leading space** after `｜DSML｜` (`128825`):
     `<｜DSML｜ calls>`, `<｜DSML｜ invoke name="ns::fn">`,
     `<｜DSML｜ parameter name="k" string="true|false">val</｜DSML｜ parameter>`.
   - `tool` role results merge into the user turn as `<tool_result>{content}</tool_result>`, sorted
     by the `tool_call.id` order of the preceding assistant turn; consecutive user/tool blocks join
     with `\n\n` under a single `<｜User｜>` token.
   - Mid-conversation `system` messages render with `<｜System｜>{content}` (plus optional
     `### Updated Tool Schemas`); `latest_reminder` renders `<｜latest_reminder｜>{content}`.
   - Required tool choice appends `\n\n<｜DSML｜ calls>\n` to the assistant prompt and initializes the
     streaming parser in `Stage::ToolCalls`.
3. **Token-Boundary-Aware Streaming Output Parser (`deepseek-recipe/src/stream/output_parser.rs`):**
   - Distinguishes `ChunkKind::SpecialToken` vs `ChunkKind::PlainTokens` so model text spelling
     literal `</think>` or `｜DSML｜` with ordinary subword tokens is treated as content, never markup.
   - Incrementally translates `<｜DSML｜ parameter ... string="true|false">` chunks into streamed
     OpenAI/Anthropic JSON `tool_calls` argument deltas (`ObjectOpen`, JSON-escaped string chunks vs
     raw JSON value chunks, `ObjectClose`) without buffering the whole tool call, and counts
     `usage.reasoning_tokens` separately from answer content.

---

## 12. Crate-by-Crate `fwe-engine` Gap Matrix & Implementation Plan

Every crate firewall in `fwe-engine/ARCHITECTURE.md` (`fwe-core` zero external deps / zero `unsafe`;
`fwe-formats` owns `serde` + bounded I/O; `fwe-runtime` zero driver deps / zero hot-path allocs;
`fwe-expert-store` owns `mmap`/`mlock`/`O_DIRECT`; `fwe-backend-gpu-kernels` `#![forbid(unsafe_code)]`)
holds cleanly for `DeepSeek-V4.1-Flash`:

| Crate | Already Exists in `fwe-engine` (`16536ec`) | Exact Additions Required for Full `DeepSeek-V4.1-Flash` |
| :--- | :--- | :--- |
| **`fwe-core`** | `IeeeLane32` (`ieee-lane32@v1`), `SplitMix64`, `ExpertBank` LRU, `swiglu_clamp`, `RopeTable` (split-half), `StageDigest` FNV-1a. *(Do NOT bend `Glm5Spec` / `McHyperConnection` / `KpoolIndexerCache`!)* | 1. `mxfp.rs`: `Ue8m0`, `E2m1` (`INT8_2X_E2M1`), `E4m3` RNE + `act_quant_fp8_ue8m0`, `quant_kv_fp4_e4m3_g16`, `quant_idx_fp4_ue8m0_g32`, and `IeeeLane32` 32-lane row dots for `MXFP4` & `MXFP8`.<br>2. `dsv41.rs`: `Dsv41Config` (parse-don't-validate), `SinglePassMhc` (`pre + eps`, shifted `pre_mix`), `Dsv41Moe` (`sqrtsoftplus`, `bias` vs `bias_vl`, `1e-20` norm).<br>3. `dsv41_csa2.rs`: adjacent-pair YaRN/plain RoPE + conjugate un-rotate, `Csa2Compressor` (`r in {1,2}`), `Csa2Indexer` + `select_candidate_blocks`, `sparse_attn_with_sink`, grouped `wo_a`/`wo_b`.<br>4. `dsv41_engram.rs`: deterministic prime layout (`384,006,168` / `384,016,682`), rolling XOR hash with `DEAD` barrier, signed-sqrt gate.<br>5. `dsv41_vit.rs`: `ImageTokenSpec` resize solver, 2D split-half RoPE, bidirectional ViT block, channel-major `3x3` `Aligner` (`gelu_erf`).<br>6. `dsv41_dspark.rs`: `MarkovHead`, `ConfidenceHead` + `STS`, lossless `PrefixScheduler` (`SPS(B)`). |
| **`fwe-formats`** | Sharded GGUF reader, `.k3xs` v1 expert store, GPT-2 BPE `BpeTokenizer`, `unicode_cat` (`\p{L},\p{M},\p{N}`). | 1. Add `GgmlType::Mxfp4 (39)` + `GgmlType::F8E4m3 (43)` in `gguf.rs` & `expert_store.rs`, plus bounded sharded **SafeTensors** reader (`safetensors.rs`) & `fwe pack-dsv41` repacker (emitting spine + `.k3xs` expert store + `.engram` page-aligned table file).<br>2. `unicode_cat.rs`: add `\p{P}` & `\p{S}`; `tokenizer.rs`: add `DeepseekV41Split`, segmented `encode_with_special_ranges`, and pure-Rust `NFKC/NFD` `Engram` `99,092`-vocab table builder + hash check.<br>3. `image_io.rs`: pure-Rust (`image` crate, zero OpenCV C++) header-bounded PNG/JPEG/WebP/GIF decode, `#FDFDFD` alpha blend, bicubic resize + `(127,127,127)` pad -> ViT patch buffer. |
| **`fwe-expert-store`** | Page-aligned `mlock` bank, `O_DIRECT` worker pool (`ExpertStoreBank`). | Add `EngramStoreReader`: `O_DIRECT` / `mmap` batch gather of `24` x `264 B` rows per module, pre-submitted asynchronously from raw `input_ids` prior to Layer 0 (plus optional UDP/TCP peer-RAM lookup client). |
| **`fwe-runtime`** | `ModelRunner`, `LayerCache`, `SeqState<C>`, `DraftHead` (1-token chained MTP), `TokenSampler`. | 1. `Dsv41Cache` (`43 x 128 x 528 B` SWA rings = `2.77 MiB`, `4` global `FP4` KV + Indexer K vectors = `890 B/tok`, `3` open compressor parity slots, `NgramHashState` history, `152 KiB` `O(1)` undo log).<br>2. `Dsv41Runner`: implements `CED` prefill (`Layers 0..19` + `L20` KV proj on `0..N`, `Decoder SWA Bounded Replay` on `N-128..N`), `Encoder SWA Bounded Replay` on persistent prefix restore, multimodal `forward_prefill_vl` span injection, and `BlockDraftHead` (`DSpark` 5-column bidirectional draft + rejection-resampling verify loop). |
| **`backend-gpu-kernels` + `cuda` / `hip` / `l0` / `cpu`** | Shared `.cu` bundle + `CUDA`/`HIP` preludes, `IeeeLane32` `Q8_1` GEMVs, ` verify-hip`/`verify-nvrtc`. | Shared `.cu` (& Level Zero OpenCL C / AVX-VNNI) kernels for: (a) `MXFP4` (`INT8_2X_E2M1` `dp4a` GEMV + `IeeeInt8Tile` WMMA/MMA/XMX prefill; optional Blackwell `FastNative` `m16n8k64.e2m1`), (b) `MXFP8` `32x32` GEMV/GEMM, (c) `Mega-mHC` single-pass kernel, (d) `CSA2` `FP4`-dequant `sparse_attn_with_sink` + `FP4` indexer Top-K / block-max filter, and (e) dense ViT bidirectional flash attention. |
| **`fwe-cli` (`serve/`)** | `SlotEngine`, `/v1/chat/completions`, `/fwe/v1/signals`, ChatML splitter. | 1. `serve/chat/dsv41.rs` (or direct vendor of MIT `deepseek-recipe-core` + `deepseek-recipe-encoding` into `fwe-cli`): V4.1 prompt rendering, `reasoning_effort` (`1..=100` + string aliases), `drop_thinking`, leading-space DSML tool schemas/namespaces, token-kind-aware streaming DSML -> JSON `tool_calls` delta parser.<br>2. Multimodal `ContentPart::ImageUrl` (`data:` base64 + optional destination-filtered HTTP fetch), `modalities.vision = true` in `/props`, `usage.reasoning_tokens`, default final-chunk token counts, and persistent `890 B/tok` global-KV disk cache. |

---

## 13. Multi-Node Home-Cluster Execution Architecture (`CSA2` Boundary Split)

Because the full 4-bit backbone + `DSpark` + `ViT` is **`281.6 GiB`** (while `Engram` is `189.1 GiB`
in `FP8` or `97.4 GiB` in 4-bit), single-node execution on `< 200 GiB` unified-memory nodes incurs
NVMe expert misses, whereas a **CSA2-boundary-aligned multi-node layout** eliminates **100% of NVMe
misses and 100% of cross-node KV traffic**:

1. **Zero-KV-Crossing Pipeline Cut at Layer 14 (`Stage 0: Layers 0..13` -> `Stage 1: Layers 14..39`):**
   - Look at Table 7.1: `Layers 0..13` consume **only** `L2` and `L8` global KV; `Layers 14..39`
     consume **only** `L14` and `L20` global KV.
   - Placing `Embed + ViT/Aligner + Layers 0..13 + DSpark` (`~103.9 GiB` at pure `4.25 bpw`) on a
     `128 GB` unified Blackwell node and `Layers 14..39 + Head` (`~149.9 GiB` for `22L` pure `4.25 bpw`
     with `4L` `27.8 GiB` on a `64 GB` DDR5 node, or all `26L` in `~157.3 GiB` on a `192 GB` unified
     RDNA 3.5 APU node with cold-tail `IQ3_KT`) means **zero KV cache bytes and zero Top-K index
     lists ever cross the network** — only one `41 KiB` 4-stream `mHC` activation + `16 B` `pre_mix`
     crosses per pipeline boundary (`< 100 us` over 10 GbE)!
   - During `CED` prefill of an `N`-token prompt, `Stage 0` runs `Layers 0..13` on `N` tokens while
     `Stage 1` runs **only `6` layers (`14..19` + `L20` `wkv/wk`)** on `N` tokens and `Layers 20..39`
     on just the final `128` tokens (`~1,000–1,520 tok/s` 16K prefill across the pair).
2. **Off-GPU `Engram` Memory Tier (`0.00 ms` Critical-Path Stall):**
   - Two `64 GB` DDR5 companion nodes hold the entire `97.4 GiB` 4-bit `Engram` table in RAM (`48.7 GiB`
     each for Layer 1 and Layer 14) — or each pipeline stage `mmap`s its local `Engram` file on Gen4
     NVMe via `io_uring`. Because `NgramHashState` depends strictly on token IDs, `Stage 0` dispatches
     both Layer-1 (`6.3 KiB`) and Layer-14 (`6.3 KiB`) lookups at the start of Layer 0, completing
     well inside Layer 0 (`~1 ms`) and Layers `0..13` (`~14 ms`) respectively.

---

## 14. Exactness & Verification Gates (Before Any Performance Work)

1. **`Dsv41Fixture` (`crates/dsv41-fixture`, tiny synthetic checkpoint like `fwe-glm5-fixture`):**
   Generated by a deterministic Python script running the real `inference/model.py` + `vision.py` +
   `engram.py` (`n_layers = 6` covering SWA `[0]`, Engram `[1]`, Encoder CSA2 `r=2` Full/Reuse `[2,3]`,
   Decoder CSA2 `r=1` Candidate-Full/Reindex `[4,5]`, `1` ViT image + interleaved text prompt, and
   `2` `DSpark` stages), dumping per-stage FNV-1a / raw `f32` tensors so `cargo test --workspace`
   proves every equation in §§2–10 offline in `< 2 s`.
2. **Tokenizer + `Engram` Hash Parity Gate:**
   - All `test_input_1..5.json` -> `test_output_1..5.txt` cases from `encoding/tests/` + all `36`
     `ImageTokenSpec::v41` resize vectors match bit-for-bit.
   - `Engram` canonical vocab builder on `v41/tokenizer.json` asserts `compressed_vocab == 99,092`,
     `P[2] == 2`, Layer 1 prime sum `== 384,006,168`, Layer 14 prime sum `== 384,016,682`.
3. **Cross-Vendor `IeeeLane32` / `IeeeInt8Tile` Silicon Gate:**
   `MXFP4` (`INT8_2X_E2M1`), `MXFP8`, `FP4` KV `sparse_attn_with_sink`, and `Mega-mHC` produce
   **`0` differing bits** across `x86_64` CPU, CUDA, RDNA 3.5 HIP, and Xe Level Zero.
