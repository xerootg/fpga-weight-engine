#!/usr/bin/env python3
"""prove_1tb_cluster.py: one canonical formula per metric for the 1 TiB XCKU5P scale-out study.

Every number in every table of docs/ku5p-1tb-scaleout-study.md is produced here, from the
constants in section 1 (each tagged with its source) and the formulas in section 2. Nothing in
the tables is typed by hand.

    python3 prove_1tb_cluster.py tables            # print all tables (markdown)
    python3 prove_1tb_cluster.py write <doc.md>     # replace the <!-- TABLE:name --> blocks in the doc
    python3 prove_1tb_cluster.py check <doc.md>     # exit 1 if any block in the doc differs
    python3 prove_1tb_cluster.py test              # unit tests (calibration proofs)

Source tags used in comments:
  [measured]    numbers measured on the one-die bench card (fwe-hw docs, m4-mig-efficiency.md,
                m2-step1-measurements.md, m2_cycle_model.py) or on the owner's production boxes
  [vivado]      Vivado 2026.1 DDR4 IP validation (hw/scripts/ku5p-board-probe, report section 10)
  [datasheet]   DS922 v1.18, DS890 v4.10, PG150 v1.4, UG583
  [literature]  published model configs or papers (REPORT.md citations)
  [assumption]  a modelling choice; stated as such in the doc and swept where it matters
"""
from __future__ import annotations

import itertools
import math
import re
import sys
import unittest
from collections import deque
from dataclasses import dataclass, field

# ----------------------------------------------------------------------------------------------
# 1. Constants (inputs)
# ----------------------------------------------------------------------------------------------

GiB = 2**30
GB = 1e9

# -- bench card, one XCKU5P, 32-bit DDR4-2666 ----------------------------------------------------
BENCH_BUS_BYTES = 4                      # [measured] 32-bit bus
BENCH_MTS = 2666                         # [measured] DDR4-2666
BENCH_UI_CLK_HZ = 333.25e6               # [measured] ui_clk
BENCH_BEAT_BYTES = 32                    # [measured] 256-bit AXI
REFRESH_FRAC = 0.0543                    # [measured] m2-step1-measurements.md: refresh share of ui_clk cycles
DQS_FRAC = 0.0028                        # [measured] DQS gate tracking
OTHER_FRAC = 0.0177                      # [measured] residual (ZQ, rank-to-rank, ...)
BENCH_STREAM_GBS_MEAS = 9.86             # [measured] H4 1 GiB stream, m4-mig-efficiency.md
BENCH_K4_CALL_GBS_MEAS = 9.67            # [measured] K=4 FFN call, 0.907 beats/cycle
BENCH_K4_GFLOPS_MEAS = 145.6             # [measured] m2-step1-measurements.md
BENCH_MAC_PER_CYCLE = 256                # [measured] fwe_0 dot path: 64 weights x 4 columns per beat
IQ4_XS_BYTES_PER_256 = 136               # [datasheet] GGUF block: 256 weights in 136 bytes
IQ4_XS_BPW = IQ4_XS_BYTES_PER_256 * 8 / 256   # 4.25

# -- the cluster configurations -------------------------------------------------------------------
STICK_GIB = 64                           # the 64 GB 4Rx4 PC4-2666V LRDIMM
STICKS = 16
POOL_GIB = STICK_GIB * STICKS            # 1024 GiB
SINGLE_SLOT_MTS = 2400                   # [vivado] LRDIMM 4R one slot: min period 833 ps (report 10.2)
DUAL_SLOT_MTS = 2133                     # [vivado] LRDIMM 4R two slots: min period 938 ps (report 10.2)
DATA_BYTES_PER_BEAT_DIMM = 8             # 72-bit ECC DIMM carries 64 data bits
AXI_BYTES_512 = 64                       # 512-bit AXI user interface
SUSTAINED_FRAC = 1 - REFRESH_FRAC - DQS_FRAC - OTHER_FRAC  # 0.9252 [measured on the bench; applied to DIMMs as an assumption]
DIE_DSP = 1824                           # [datasheet] DS890 Table 9, KU5P
DIE_LUT = 216_960                        # [datasheet]
DIE_URAM_MIB = 64 * 288 * 1024 / 8 / 2**20   # 64 URAM x 288 Kb = 2.25 MiB
DIE_BRAM36 = 480                         # [datasheet]
DIE_BRAM36_BYTES = 36 * 1024 // 8        # 4608 B per RAMB36E2
NVME_GBS_PER_DIE = 3.5                   # [measured] Gen3 x4 payload on the bench card (3.4 to 3.75 measured; 3.5 used)
M2_PER_DIE = 1

# -- fabric link model ---------------------------------------------------------------------------
LINK_GBPS_QUAD = 4 * 25.78125            # 4 GTY lanes at 25.78125 Gb/s (CAUI-4 lane rate)
AURORA_EFF = 64 / 66 * 0.97              # 64b66b line code and ~3% framing [assumption]
LINK_GBS = LINK_GBPS_QUAD * AURORA_EFF / 8   # payload GB/s per 100G link
HOP_LAT_S = 250e-9                       # [assumption] per-hop store-and-forward latency in fabric; swept in the doc
HOST_LINK_RTT_S = 10e-6                  # [assumption] 100G raw-L2 FPGA <-> host NIC round trip; measured 10GbE RTTs were 53-108 us
FREE_QUADS_PER_DIE = 3                   # quads 225, 226, 227 (224 carries the NVMe root port)

# -- weight formats (bits per weight) --------------------------------------------------------------
FORMATS = {
    #  name        bpw     quality note (literature / measured), source
    "Q8_0":     (8.50,  "reference class; KLD not in local corpus", "literature"),
    "Q6_K":     (6.56,  "KLD 0.0055 vs FP16 (Llama-3-8B, UD-Q6_K)", "literature"),
    "Q4_K_M":   (4.89,  "KLD 0.028 to 0.031 (Llama-3-8B)", "literature"),
    "IQ4_XS":   (4.25,  "KLD 0.036 (Llama-3-8B); 0.0088 (Mistral-7B)", "literature"),
    "IQ3_XXS":  (3.06,  "KLD 0.18 at 3.05 bpw (Llama-3-8B); 0.033 (Mistral-7B)", "literature"),
    "IQ2_XS":   (2.31,  "no local KLD; in production as the expert tier of the owner's 2-bit GLM-5.3-Flash", "measured-live"),
    "IQ2_XXS":  (2.06,  "no local KLD; QTIP 2-bit (trellis) Llama-2-7B ppl 6.08 vs FP16 5.12 is the 2-bit reference", "literature"),
    "CPTC-2b":  (None,  "shipped codec; +0.87 dB SQNR over flat 2-bit Lloyd-Max; no KLD measured", "measured"),
    "UD-IQ1_S": (1.61,  "effective expert bpw FITTED so the Kimi K3 file with a Q6_K spine is 594 GB (nominal IQ1_S 1.56; the Unsloth mix lifts some tensors); served at 1.93 tok/s SSD-bound on the owner's DGX Spark", "fitted to a measured file size"),
    "MXFP4":    (4.25,  "native QAT format of Kimi K3.1 Pro: 4-bit mantissas, one 8-bit shared exponent per 32 (4.25 bpw); no requantisation loss", "literature"),
}
SPARK_GBS = 273.0                        # [measured] DGX Spark LPDDR5X streaming ceiling used in the squeeze ledger
SPARK_K3_GB_PER_TOKEN = 44.0             # [measured] Kimi K3 UD-IQ1_S bytes per token on the Spark
SPARK_K3_FILE_GB = 594.0                 # [measured] Unsloth UD-IQ1_S file size
SPARK_K3_TOK_S = 1.93                    # [measured] SSD-bound decode on the 128 GB Spark
CPTC_TRANSITION_BITS = 2                 # [measured] cptc.rs: 2-bit transitions
CPTC_ROW_SCALE_BYTES = 4                 # [measured] f32 row scale
CPTC_BEAT_PAD = 32                       # [measured] rows padded to 32-byte beats
DENSE_FORMAT = "Q8_0"                    # dense spine (attention, shared expert, router, norms, head)
DENSE_FORMAT_ALT = "Q6_K"

# -- MTP / speculation ---------------------------------------------------------------------------
MTP_ACCEPT_MEAS = {                      # per-draft acceptance probabilities
    "Qwen4-35B-A3B MTP (measured, 128k ctx)": 0.896,      # [measured] project ledger
    "GLM-5.3-Flash exact MTP alone, temp 0": 0.84,         # [measured] QUANT_COMBOS.md
    "GLM-5.3-Flash exact MTP, temp 1.0": 0.74,             # [measured]
}
MTP_K = 3
MTP_DRAFT_LAYER_EQUIV = 1.0              # [assumption] one draft layer per drafted token (Qwen3.8 has 1 MTP layer)
BENCH_K4_VS_K1_ENGINE = 810.5 / 805.8    # [measured] m2-kcolumn.md: K=4 costs 0.6% more engine time than K=1

# -- hosts (attention / KV partner) ------------------------------------------------------------------
HOSTS = {
    # name: (DRAM GB/s, dense TFLOP/s usable for attention, memory GB available for spine + KV, source)
    "mini-PC x86 (Ryzen 9 7945HX class, DDR5-5600 dual)": (80.0, 0.92, 90.0, "[datasheet] 89.6 GB/s spec; 80 used; 96 GB DDR5, 90 usable. 0.92 TFLOP/s = measured CPU IQ4_XS kernel on the bench i7, used as the CPU proxy"),
    "RTX 3090/4090 24 GB":                               (936.0, 80.0, 22.0, "[datasheet] 3090 936 GB/s; 80 TFLOP/s = conservative fp16 tensor share; 22 of 24 GB usable"),
    "Strix Halo 128 GB box":                             (256.0, 25.0, 120.0, "[datasheet] 256 GB/s LPDDR5X-8000; 25 TFLOP/s fp16 class; 120 of 128 GB usable"),
}
MOE_EXTRA_COLUMN_FRAC = 0.61             # [measured] QUANT_COMBOS.md: each extra verify column costs 61% of a step (GLM-5.3-Flash exact MTP), set by new expert bytes
KV_FORMAT_BYTES_PER_ELEM = 1.0625        # q8_0 KV cache: 1 byte + 1/16 scale [datasheet]

# -- tiers ---------------------------------------------------------------------------------------
TIER3_DSP_USED = 1536                    # [assumption] 1,536 of 1,824 DSP48E2 in the array
TIER3_PACK = 2                           # [datasheet] two INT4xINT8 products per DSP48E2 (27x18 pre-adder packing)
TIER3_DSP_HZ = 500e6                     # [assumption] DS922 lists DSP48E2 above 600 MHz at -2; 500 used
TIER1_AXI_BYTES = 64                     # 512-bit AXI widened datapath
TIER1_WEIGHTS_PER_BEAT_IQ4 = 256 / IQ4_XS_BYTES_PER_256 * TIER1_AXI_BYTES   # 120.5
TIER1_K_MAX = 4

# ----------------------------------------------------------------------------------------------
# 1b. Model roster (dimensions from public configs unless tagged; params are recomputed from dims)
# ----------------------------------------------------------------------------------------------


@dataclass
class Model:
    name: str
    layers: int
    hidden: int
    vocab: int
    moe_layers: int
    experts: int            # routed experts per MoE layer
    active: int             # routed experts used per token
    shared: int             # shared experts per MoE layer
    expert_inter: int
    dense_layers: int = 0
    dense_inter: int = 0
    attn: str = "GQA"       # GQA | MLA | hybrid
    q_heads: int = 0
    kv_heads: int = 0
    head_dim: int = 128
    full_attn_layers: int | None = None   # hybrid models: layers that keep a KV cache
    mla_kv_elems: int = 0   # MLA: compressed KV + rope elems per token per layer
    q_lora: int = 0
    kv_lora: int = 0
    qk_rope: int = 0
    qk_nope: int = 0
    v_dim: int = 0
    linear_attn_state_bytes: int = 0      # fixed recurrent state, all layers
    expert_in: int = 0      # latent MoE width (0 = hidden): experts work in a projected space
    attn_extra_per_layer: int = 0        # KDA gates / DSA indexer / latent projections not covered by the GQA or MLA formula
    spine_fmt: str = ""     # per-model spine format override (Kimi K3: the owner keeps Q6_K)
    published_total_b: float = 0.0
    published_active_b: float = 0.0
    source: str = ""
    dims_note: str = ""

    # ---- parameter counts (the canonical formulas) ----
    def expert_params(self) -> int:
        return 3 * (self.expert_in or self.hidden) * self.expert_inter

    def routed_params(self) -> int:
        return self.moe_layers * self.experts * self.expert_params()

    def shared_params(self) -> int:
        return self.moe_layers * self.shared * self.expert_params()

    def dense_ffn_params(self) -> int:
        return self.dense_layers * 3 * self.hidden * self.dense_inter

    def attn_params_per_layer(self) -> int:
        if self.attn == "MLA":
            q = self.hidden * self.q_lora + self.q_lora * self.q_heads * (self.qk_nope + self.qk_rope)
            kv = self.hidden * (self.kv_lora + self.qk_rope) + self.kv_lora * self.q_heads * (self.qk_nope + self.v_dim)
            o = self.q_heads * self.v_dim * self.hidden
            return q + kv + o
        q = self.hidden * self.q_heads * self.head_dim
        kv = 2 * self.hidden * self.kv_heads * self.head_dim
        o = self.q_heads * self.head_dim * self.hidden
        return q + kv + o

    def attn_params(self) -> int:
        return self.layers * (self.attn_params_per_layer() + self.attn_extra_per_layer)

    def embed_params(self) -> int:
        return 2 * self.vocab * self.hidden

    def router_params(self) -> int:
        return self.moe_layers * self.hidden * self.experts

    def latent_proj_params(self) -> int:
        """Latent MoE: hidden -> latent before the experts and latent -> hidden after (per MoE layer)."""
        if not self.expert_in or self.expert_in == self.hidden:
            return 0
        return self.moe_layers * 2 * self.hidden * self.expert_in

    def total_params(self) -> int:
        return (self.routed_params() + self.shared_params() + self.dense_ffn_params()
                + self.attn_params() + self.embed_params() + self.router_params() + self.latent_proj_params())

    def dense_params(self) -> int:
        """Everything that is read for every token (stays at the dense format)."""
        return self.total_params() - self.routed_params()

    def active_params(self) -> int:
        return (self.dense_params() - self.vocab * self.hidden        # input embedding row lookup is free
                + self.moe_layers * self.active * self.expert_params())

    # ---- KV cache ----
    def kv_elems_per_token(self) -> int:
        if self.attn == "MLA":
            n = self.full_attn_layers if self.full_attn_layers is not None else self.layers
            return n * self.mla_kv_elems
        n = self.full_attn_layers if self.full_attn_layers is not None else self.layers
        return n * 2 * self.kv_heads * self.head_dim

    def kv_bytes_per_token(self) -> float:
        return self.kv_elems_per_token() * KV_FORMAT_BYTES_PER_ELEM


MODELS: list[Model] = [
    Model("Kimi K3.1 Pro (2.8T MoE, flagship case)", layers=93, hidden=7168, vocab=163840, moe_layers=92,
          experts=896, active=16, shared=2, expert_inter=3072, expert_in=3584, dense_layers=1, dense_inter=18432,
          attn="MLA", q_heads=96, q_lora=1536, kv_lora=512, qk_rope=64, qk_nope=128, v_dim=128,
          mla_kv_elems=512 + 64, full_attn_layers=23, attn_extra_per_layer=250_000_000, spine_fmt="Q6_K",
          published_total_b=2800, published_active_b=104,
          source="[brief] 93 layers, 896 experts top-16 + 2 shared, expert hidden 3072 in a 3584 latent, hidden 7168, 96 heads, KDA + gated DSA; [measured] 896 experts / 16 used. Attention is modelled with the MLA shape in every layer (the KDA layers' projections are of that size) plus a fitted 250M per layer for KDA gates, the DSA indexer and conv kernels; latent projections are counted explicitly. 23 layers keep a KV cache [assumption]",
          dims_note="latent-MoE dims from the brief; the 250M per-layer attention extra is a fit (active parameters, 594 GB file)"),
    Model("Kimi K2.5 (K2 architecture, 1T MoE)", layers=61, hidden=7168, vocab=163840, moe_layers=60,
          experts=384, active=8, shared=1, expert_inter=2048, dense_layers=1, dense_inter=18432,
          attn="MLA", q_heads=64, q_lora=1536, kv_lora=512, qk_rope=64, qk_nope=128, v_dim=128,
          mla_kv_elems=512 + 64, published_total_b=1043, published_active_b=32,
          source="[literature] Kimi K2 config.json (K2.5 reuses it)"),
    Model("DeepSeek-V3 / R1 (671B MoE)", layers=61, hidden=7168, vocab=129280, moe_layers=58,
          experts=256, active=8, shared=1, expert_inter=2048, dense_layers=3, dense_inter=18432,
          attn="MLA", q_heads=128, q_lora=1536, kv_lora=512, qk_rope=64, qk_nope=128, v_dim=128,
          mla_kv_elems=512 + 64, published_total_b=671, published_active_b=37,
          source="[literature] DeepSeek-V3 config.json / technical report"),
    Model("Qwen3-235B-A22B", layers=94, hidden=4096, vocab=151936, moe_layers=94,
          experts=128, active=8, shared=0, expert_inter=1536, attn="GQA", q_heads=64, kv_heads=4,
          head_dim=128, published_total_b=235, published_active_b=22,
          source="[literature] Qwen3 config.json"),
    Model("GLM-5.3-Flash (owner's live 2-bit model)", layers=43, hidden=5120, vocab=154880, moe_layers=43,
          experts=288, active=8, shared=1, expert_inter=1536, attn="hybrid", q_heads=40, kv_heads=4,
          head_dim=128, full_attn_layers=11, published_total_b=0, published_active_b=0,
          source="[measured] 43 MoE layers x 288 experts, 8 routed + 1 shared, record 15-18 MB at Q4 (QUANT_COMBOS.md); hidden/inter chosen to reproduce the record size; attention split [assumption]",
          dims_note="expert size fitted to the measured 15-18 MB Q4 record; attention dims are an assumption"),
    Model("Qwen3-Next-80B-A3B", layers=48, hidden=2048, vocab=151936, moe_layers=48,
          experts=512, active=10, shared=1, expert_inter=512, attn="hybrid", q_heads=16, kv_heads=2,
          head_dim=256, full_attn_layers=12, published_total_b=80, published_active_b=3,
          source="[literature] Qwen3-Next config.json; [measured] 48 x 512 = 24,576 experts, 1.46 GiB dense trunk at IQ4_XS"),
    Model("Qwen4-35B-A3B", layers=41, hidden=2048, vocab=151936, moe_layers=41,
          experts=256, active=8, shared=1, expert_inter=512, attn="hybrid", q_heads=32, kv_heads=4,
          head_dim=128, full_attn_layers=11, published_total_b=35, published_active_b=3,
          source="[measured] experts 512 x 2048 gate/up (m3-pipelined-engine.md), 30 GDN + 11 QSA layers; expert count 256 is fitted to 35B [assumption]",
          dims_note="expert count fitted to the published 35B total"),
    Model("Llama-3.1-405B (dense)", layers=126, hidden=16384, vocab=128256, moe_layers=0,
          experts=0, active=0, shared=0, expert_inter=0, dense_layers=126, dense_inter=53248,
          attn="GQA", q_heads=128, kv_heads=8, head_dim=128, published_total_b=405, published_active_b=405,
          source="[literature] Llama-3.1 config.json"),
]

# ----------------------------------------------------------------------------------------------
# 2. Formulas (one per metric)
# ----------------------------------------------------------------------------------------------


def peak_gbs(mts: int, data_bytes: int) -> float:
    """Pin peak = transfers/s x data bytes per transfer."""
    return mts * 1e6 * data_bytes / GB


def sustained_gbs(mts: int, data_bytes: int) -> float:
    """Sustained read = pin peak x (1 - refresh - DQS tracking - other), the measured MIG floor."""
    return peak_gbs(mts, data_bytes) * SUSTAINED_FRAC


def ui_clk_mhz(mts: int) -> float:
    """DDR4 MIG user clock = memory clock / 4 = MT/s / 8 (4:1 PHY ratio; 2666 MT/s gives 333.25 MHz)."""
    return mts / 8


def bpw(fmt: str, row_len: int) -> float:
    """Bits per weight; CPTC depends on the row length through its 4-byte scale and 32-byte padding."""
    if fmt == "CPTC-2b":
        payload = row_len * CPTC_TRANSITION_BITS / 8 + CPTC_ROW_SCALE_BYTES
        padded = math.ceil(payload / CPTC_BEAT_PAD) * CPTC_BEAT_PAD
        return padded * 8 / row_len
    return FORMATS[fmt][0]


def spine_fmt_of(m: Model, dense_fmt: str) -> str:
    return m.spine_fmt or dense_fmt


def expert_bytes(m: Model, fmt: str) -> float:
    """One routed expert: gate and up rows have length expert_in, the down rows length expert_inter;
    the CPTC row scale makes bpw depend on the row length, so each matrix carries its own bpw."""
    if m.experts == 0:
        return 0.0
    din = m.expert_in or m.hidden
    return (2 * din * m.expert_inter * bpw(fmt, din) + din * m.expert_inter * bpw(fmt, m.expert_inter)) / 8


def dense_ffn_bytes(m: Model, fmt: str) -> float:
    if m.dense_layers == 0:
        return 0.0
    return m.dense_layers * (2 * m.hidden * m.dense_inter * bpw(fmt, m.hidden)
                             + m.hidden * m.dense_inter * bpw(fmt, m.dense_inter)) / 8


def footprint_bytes(m: Model, expert_fmt: str, dense_fmt: str = DENSE_FORMAT) -> float:
    """Weight bytes = FFN params (routed experts and dense FFN layers) x expert bpw/8
    + spine (attention, shared experts, routers, embeddings, head) x dense bpw/8."""
    ffn = m.moe_layers * m.experts * expert_bytes(m, expert_fmt) + dense_ffn_bytes(m, expert_fmt)
    return ffn + (m.dense_params() - m.dense_ffn_params()) * bpw(spine_fmt_of(m, dense_fmt), m.hidden) / 8


def active_bytes_per_token(m: Model, expert_fmt: str, dense_fmt: str = DENSE_FORMAT) -> float:
    ffn = m.moe_layers * m.active * expert_bytes(m, expert_fmt) + dense_ffn_bytes(m, expert_fmt)
    spine = (m.dense_params() - m.dense_ffn_params() - m.vocab * m.hidden) * bpw(spine_fmt_of(m, dense_fmt), m.hidden) / 8
    return ffn + spine


def kv_tokens_fit(m: Model, expert_fmt: str, pool_bytes: float = POOL_GIB * GiB) -> float:
    free = pool_bytes - footprint_bytes(m, expert_fmt)
    return max(0.0, free) / m.kv_bytes_per_token() if m.kv_bytes_per_token() else float("inf")


def expected_max_load(balls: int, bins: int) -> float:
    """Expected maximum bin occupancy when `balls` routed experts land on `bins` dies uniformly.

    Exact: a dynamic programme over the bins tracks (balls placed, max so far) with the multinomial
    count of each placement; cheap for balls <= 10 and bins <= 16.
    """
    if bins <= 1:
        return float(balls)
    total = bins ** balls
    # count assignments by max load via DP over bins: ways[c][m] = assignments of c balls into
    # processed bins with max m
    from math import comb
    ways = {(0, 0): 1}
    for _ in range(bins):
        nxt: dict[tuple[int, int], int] = {}
        for (c, m), w in ways.items():
            for j in range(0, balls - c + 1):
                key = (c + j, max(m, j))
                nxt[key] = nxt.get(key, 0) + w * comb(balls - c, j)
        ways = nxt
    return sum(m * w for (c, m), w in ways.items() if c == balls) / total


@dataclass
class Topology:
    name: str
    n: int
    edges: list[tuple[int, int]]
    link_gbs: float
    directed: bool = False

    def degree(self) -> int:
        d = [0] * self.n
        for a, b in self.edges:
            d[a] += 1
            if not self.directed:
                d[b] += 1
        return max(d)

    def diameter(self) -> int:
        adj = [[] for _ in range(self.n)]
        for a, b in self.edges:
            adj[a].append(b)
            if not self.directed:
                adj[b].append(a)
        worst = 0
        for s in range(self.n):
            dist = [-1] * self.n
            dist[s] = 0
            q = deque([s])
            while q:
                u = q.popleft()
                for v in adj[u]:
                    if dist[v] < 0:
                        dist[v] = dist[u] + 1
                        q.append(v)
            if min(dist) < 0:
                return 10**9
            worst = max(worst, max(dist))
        return worst

    def bisection_gbs(self) -> float:
        """Minimum cut separating any half of the nodes (exact for n <= 16)."""
        best = None
        nodes = range(self.n)
        for half in itertools.combinations(nodes, self.n // 2):
            if 0 not in half:
                continue
            hs = set(half)
            cut = sum(1 for a, b in self.edges if (a in hs) != (b in hs))
            best = cut if best is None else min(best, cut)
        return (best or 0) * self.link_gbs * (1 if self.directed else 2)


def topo_chain(n: int, link: float) -> Topology:
    return Topology(f"{n}-die one-way daisy chain (directed ring)", n, [(i, (i + 1) % n) for i in range(n)], link, directed=True)


def topo_ring(n: int, link: float) -> Topology:
    return Topology(f"{n}-die bidirectional ring", n, [(i, (i + 1) % n) for i in range(n)], link)


def topo_moebius(n: int, link: float) -> Topology:
    """Ring plus a chord to the opposite node: degree 3, the most a die with 3 free quads can do."""
    e = [(i, (i + 1) % n) for i in range(n)] + [(i, i + n // 2) for i in range(n // 2)]
    return Topology(f"{n}-die ring + opposite chords (degree 3)", n, e, link)


def topo_hypercube(dim: int, link: float) -> Topology:
    n = 2 ** dim
    e = [(i, i ^ (1 << b)) for i in range(n) for b in range(dim) if i < i ^ (1 << b)]
    return Topology(f"{n}-die hypercube (degree {dim})", n, e, link)


def topo_torus(rows: int, cols: int, link: float) -> Topology:
    n = rows * cols
    e = set()
    for r in range(rows):
        for c in range(cols):
            a = r * cols + c
            for b in (r * cols + (c + 1) % cols, ((r + 1) % rows) * cols + c):
                if a != b:
                    e.add((min(a, b), max(a, b)))
    return Topology(f"{rows}x{cols} torus (degree 4)", n, sorted(e), link)


def layer_sync_s(topo: Topology, payload_bytes: float, hop_lat: float = HOP_LAT_S) -> float:
    """Per-layer reduce + broadcast of the hidden vector: 2 x (diameter x hop latency + serialisation)."""
    return 2 * (topo.diameter() * hop_lat + payload_bytes / (topo.link_gbs * GB))


@dataclass
class Cluster:
    name: str
    dies: int
    sticks_per_die: int
    mts: int

    def per_die_peak(self) -> float:
        return peak_gbs(self.mts, DATA_BYTES_PER_BEAT_DIMM)

    def per_die_sustained(self) -> float:
        return sustained_gbs(self.mts, DATA_BYTES_PER_BEAT_DIMM)

    def pool_gib(self) -> int:
        return self.dies * self.sticks_per_die * STICK_GIB

    def cluster_sustained(self) -> float:
        return self.dies * self.per_die_sustained()

    def nvme_gbs(self) -> float:
        return self.dies * M2_PER_DIE * NVME_GBS_PER_DIE

    def cold_load_s(self, bytes_: float) -> float:
        return bytes_ / (self.nvme_gbs() * GB)

    def topology(self) -> Topology:
        return topo_hypercube(3, LINK_GBS) if self.dies == 8 else topo_moebius(self.dies, LINK_GBS)


CLUSTERS = [
    Cluster("8 x XCKU5P, 2 sticks per die (dual slot, DDR4-2133)", 8, 2, DUAL_SLOT_MTS),
    Cluster("16 x XCKU5P, 1 stick per die (single slot, DDR4-2400)", 16, 1, SINGLE_SLOT_MTS),
]
CLUSTER_2TIB = Cluster("16 x XCKU5P, 2 sticks per die (32 sticks, dual slot, DDR4-2133)", 16, 2, DUAL_SLOT_MTS)
ALL_CLUSTERS = CLUSTERS + [CLUSTER_2TIB]


def tier1_mac_per_s(mts: int) -> float:
    """Tier 1 engine: the measured 256 MAC/cycle datapath doubled with the 512-bit AXI, at ui_clk."""
    return 2 * BENCH_MAC_PER_CYCLE * ui_clk_mhz(mts) * 1e6


def tier3_mac_per_s() -> float:
    return TIER3_DSP_USED * TIER3_PACK * TIER3_DSP_HZ


@dataclass
class Tier:
    name: str
    expert_fmt: str
    mac_per_s_fn: object
    k_cap: int | None
    mtp: bool
    inline_decoder: bool


TIERS = [
    Tier("Tier 1: today's engine at 512-bit AXI, IQ4_XS experts, K<=4", "IQ4_XS", tier1_mac_per_s, 4, False, False),
    Tier("Tier 2: + inline fabric trellis/codebook decode (2-bit experts) + MTP K=3", "CPTC-2b", tier1_mac_per_s, 4, True, True),
    Tier("Tier 3: + packed INT4xINT8 DSP array for prefill (2-bit experts, MTP)", "CPTC-2b", lambda mts: tier3_mac_per_s(), None, True, True),
]


def pool_bytes_per_token(m: Model, cl: Cluster, expert_fmt: str, placement: str, dense_fmt: str = DENSE_FORMAT) -> float:
    """Weight bytes the busiest die streams for one token.

    sliced:  every die holds a 1/N slice of every expert (tensor-parallel inside the expert), so the
             routed bytes divide evenly: bytes / N.
    per-die: whole experts live on single dies; the busiest die streams E[max load] experts per layer.
    Dense FFN layers (if any) are always sliced and carry the expert format (they are FFN weights).
    """
    exp_bytes = expert_bytes(m, expert_fmt)
    dense_ffn = dense_ffn_bytes(m, expert_fmt) / cl.dies
    if placement == "sliced":
        return m.moe_layers * m.active * exp_bytes / cl.dies + dense_ffn
    worst = expected_max_load(m.active, cl.dies) if m.active else 0.0
    return m.moe_layers * worst * exp_bytes + dense_ffn


def spine_bytes(m: Model, dense_fmt: str = DENSE_FORMAT) -> float:
    """Attention, shared experts, routers, norms and the output head: read every token."""
    return (m.dense_params() - m.dense_ffn_params() - m.vocab * m.hidden) * bpw(spine_fmt_of(m, dense_fmt), m.hidden) / 8


def decode_ms(m: Model, cl: Cluster, expert_fmt: str, host: str | None, ctx_tokens: int,
              attention_on: str = "host", placement: str = "sliced", dense_fmt: str = DENSE_FORMAT,
              hop_lat: float = HOP_LAT_S) -> dict:
    """Plain K=1 decode time per token.

    pool  = busiest-die weight bytes / per-die sustained GB/s
    sync  = layers x (reduce + broadcast of the hidden vector over the fabric)
    spine = (attention + shared + head bytes + ctx x KV bytes) / host DRAM GB/s   (attention on host)
            or / cluster sustained GB/s                                         (attention sharded on the pool)
    link  = layers x one host round trip + serialisation of the hidden vector both ways (host case)
    fit   = host spine + KV must fit the host memory; otherwise the row is marked
    """
    topo = cl.topology()
    pool_s = pool_bytes_per_token(m, cl, expert_fmt, placement, dense_fmt) / (cl.per_die_sustained() * GB)
    sync_s = m.layers * layer_sync_s(topo, m.hidden * 2, hop_lat)
    sp = spine_bytes(m, dense_fmt)
    kv_bytes = ctx_tokens * m.kv_bytes_per_token()
    ffn_bytes = footprint_bytes(m, expert_fmt, dense_fmt) - sp - m.vocab * m.hidden * bpw(spine_fmt_of(m, dense_fmt), m.hidden) / 8
    if attention_on == "host":
        gbs, _, cap_gb, _ = HOSTS[host]
        spine_s = (sp + kv_bytes) / (gbs * GB)
        link_s = m.layers * (HOST_LINK_RTT_S + 2 * m.hidden * 2 / (LINK_GBS * GB))
        fits_host = (sp + kv_bytes) <= cap_gb * GB
        fits_pool = ffn_bytes <= cl.pool_gib() * GiB
    else:
        spine_s = (sp + kv_bytes) / (cl.cluster_sustained() * GB)
        link_s = 0.0
        fits_host = True
        fits_pool = (footprint_bytes(m, expert_fmt, dense_fmt) + kv_bytes) <= cl.pool_gib() * GiB
    total = pool_s + sync_s + spine_s + link_s
    return {"pool_ms": pool_s * 1e3, "sync_ms": sync_s * 1e3, "spine_ms": spine_s * 1e3,
            "link_ms": link_s * 1e3, "total_ms": total * 1e3, "tok_s": 1e3 / (total * 1e3),
            "fits": fits_host and fits_pool, "fits_host": fits_host, "fits_pool": fits_pool}


def overflow_decode_ms(m: Model, cl: Cluster, expert_fmt: str, host: str, ctx: int) -> dict:
    """Decode when the footprint exceeds the pool: the overflow fraction of every expert read comes from the
    NVMe array instead of DDR4 (uniform expert hotness [assumption]; a hot-set cache does better)."""
    d = decode_ms(m, cl, expert_fmt, host, ctx, "host")
    fp = footprint_bytes(m, expert_fmt)
    pool = cl.pool_gib() * GiB
    if fp <= pool:
        return {**d, "overflow_gib": 0.0, "nvme_ms": 0.0}
    frac = (fp - pool) / fp
    routed_bytes = m.moe_layers * m.active * expert_bytes(m, expert_fmt)
    nvme_ms = frac * routed_bytes / (cl.nvme_gbs() * GB) * 1e3
    dram_pool_ms = d["pool_ms"] - frac * (routed_bytes / cl.dies) / (cl.per_die_sustained() * GB) * 1e3
    total = d["total_ms"] - d["pool_ms"] + dram_pool_ms + nvme_ms
    return {**d, "overflow_gib": (fp - pool) / GiB, "nvme_ms": nvme_ms, "pool_ms": dram_pool_ms,
            "total_ms": total, "tok_s": 1e3 / total}


def mtp_tokens_per_step(accept: float, k: int = MTP_K) -> float:
    """Expected accepted tokens per step with k drafts: (1 - a^(k+1)) / (1 - a)."""
    if accept >= 1.0:
        return k + 1.0
    return (1 - accept ** (k + 1)) / (1 - accept)


def mtp_step_factor(m: Model, k: int = MTP_K) -> float:
    """Step cost relative to a plain token when k+1 columns are verified in one pass.

    Dense model: the pass is stream-bound, K<=4 costs +0.6% (measured on the bench engine).
    MoE: every extra column routes to mostly new experts; measured marginal cost 0.61 of a step per
    extra column (GLM-5.3-Flash exact MTP ledger), i.e. 1 + 0.61 k.
    """
    if m.experts == 0:
        return BENCH_K4_VS_K1_ENGINE
    return 1 + MOE_EXTRA_COLUMN_FRAC * k


def mtp_tok_s(plain_ms: float, m: Model, accept: float, k: int = MTP_K) -> float:
    """Accepted tokens per step / (step factor x plain step + k draft-layer passes)."""
    draft_ms = k * MTP_DRAFT_LAYER_EQUIV * plain_ms / m.layers
    return mtp_tokens_per_step(accept, k) / (plain_ms * mtp_step_factor(m, k) + draft_ms) * 1e3


def expected_distinct(draws: int, population: int) -> float:
    """Expected distinct experts touched by `draws` uniform picks from `population`."""
    if population == 0:
        return 0.0
    return population * (1 - (1 - 1 / population) ** draws)


def prefill_tok_s(m: Model, cl: Cluster, tier: Tier, host: str | None = "RTX 3090/4090 24 GB", chunk: int = 512,
                  ctx: int = 8192) -> dict:
    """Prefill of a `chunk`-token batch processed K columns at a time (K = tier cap or the whole chunk).

    per pass, per layer:
      stream  = distinct experts touched by K x active draws, sliced over the dies, / per-die sustained
      compute = K x active MACs per layer / (dies x MAC/s of the tier)
      layer   = max(stream, compute) + fabric sync
    host:     2 x spine params x chunk FLOP + attention scores 4 x chunk x ctx x hidden x attn layers,
              at the host's TFLOP/s, or at the pool's tier MAC rate when host is None (attention on the pool)
    tok/s = chunk / (passes x sum of layers + host)
    """
    k = chunk if tier.k_cap is None else min(tier.k_cap, chunk)
    passes = math.ceil(chunk / k)
    exp_bytes = expert_bytes(m, tier.expert_fmt)
    distinct = expected_distinct(k * m.active, m.experts) if m.experts else 0.0
    per_die = cl.per_die_sustained() * GB
    dense_ffn = dense_ffn_bytes(m, tier.expert_fmt) / cl.dies
    stream_s = (m.moe_layers * distinct * exp_bytes / cl.dies + dense_ffn) / per_die
    macs = k * (m.moe_layers * m.active * m.expert_params() + m.dense_ffn_params())
    compute_s = macs / (cl.dies * tier.mac_per_s_fn(cl.mts))
    sync_s = m.layers * layer_sync_s(cl.topology(), m.hidden * 2 * k)
    pass_s = max(stream_s, compute_s) + sync_s
    n_attn = m.full_attn_layers if m.full_attn_layers is not None else m.layers
    host_flop = 2 * (m.dense_params() - m.dense_ffn_params() - m.vocab * m.hidden) * chunk \
        + 4 * chunk * (ctx + chunk / 2) * m.hidden * n_attn
    pool_flops = 2 * cl.dies * tier.mac_per_s_fn(cl.mts)
    host_s = host_flop / (HOSTS[host][1] * 1e12 if host else pool_flops)
    total = passes * pass_s + host_s
    return {"k": k, "passes": passes, "stream_s": stream_s * passes, "compute_s": compute_s * passes,
            "host_s": host_s, "tok_s": chunk / total, "bound": "stream" if stream_s >= compute_s else "compute"}


def iq2xxs_decoders_needed(per_die_gbs: float, ui_mhz: float) -> dict:
    """Codebook decode rate the fabric must sustain to keep up with the wire.

    IQ2_XXS: 256 weights per 66 bytes; each 8 weights = one 256-entry grid lookup (2 KB table).
    A RAMB36E2 (4,608 B) holds the grid and serves 2 lookups per clock (dual port).
    """
    bytes_per_clk = per_die_gbs * GB / (ui_mhz * 1e6)
    weights_per_clk = bytes_per_clk * 256 / 66
    lookups_per_clk = weights_per_clk / 8
    brams = math.ceil(lookups_per_clk / 2)
    return {"weights_per_clk": weights_per_clk, "lookups_per_clk": lookups_per_clk,
            "brams": brams, "bram_pct": brams / DIE_BRAM36 * 100}


def cptc_decoders_needed(per_die_gbs: float, ui_mhz: float, luts_per_decoder: int = 24) -> dict:
    """Trellis decode: one 8-state step per weight per decoder per clock; rows decode independently,
    so the wire rate sets the number of parallel decoders. 24 LUTs per decoder [assumption]:
    3-bit state + 8x4 next-state/centroid table + 8-bit output mux."""
    bytes_per_clk = per_die_gbs * GB / (ui_mhz * 1e6)
    weights_per_clk = bytes_per_clk * 8 / CPTC_TRANSITION_BITS
    decoders = math.ceil(weights_per_clk)
    return {"weights_per_clk": weights_per_clk, "decoders": decoders,
            "luts": decoders * luts_per_decoder, "lut_pct": decoders * luts_per_decoder / DIE_LUT * 100}


# ----------------------------------------------------------------------------------------------
# 3. Tables
# ----------------------------------------------------------------------------------------------


def f1(x):
    return f"{x:,.1f}"


def f2(x):
    return f"{x:,.2f}"


def f0(x):
    return f"{x:,.0f}"


def table(headers: list[str], rows: list[list[str]]) -> str:
    out = ["| " + " | ".join(headers) + " |", "|" + "---|" * len(headers)]
    out += ["| " + " | ".join(r) + " |" for r in rows]
    return "\n".join(out)


def t_hardware() -> str:
    rows = []
    for cl in CLUSTERS:
        rows.append([cl.name, f0(cl.pool_gib()), f2(cl.per_die_peak()), f2(cl.per_die_sustained()),
                     f1(cl.dies * cl.per_die_peak()), f1(cl.cluster_sustained()), f0(ui_clk_mhz(cl.mts)),
                     f0(cl.dies * DIE_DSP), f1(cl.dies * DIE_URAM_MIB), f1(cl.nvme_gbs()),
                     f0(cl.cold_load_s(POOL_GIB * GiB))])
    return table(["Configuration", "Pool GiB", "Pin peak GB/s per die", "Sustained GB/s per die",
                  "Cluster pin peak GB/s", "Cluster sustained GB/s", "ui_clk MHz (512-bit AXI)",
                  "DSP48E2", "URAM MiB", "NVMe load GB/s", "Cold load 1 TiB s"], rows)


def t_topology() -> str:
    rows = []
    hidden = 7168
    for topo in (topo_chain(8, LINK_GBS), topo_ring(8, LINK_GBS), topo_hypercube(3, LINK_GBS),
                 topo_chain(16, LINK_GBS), topo_ring(16, LINK_GBS), topo_moebius(16, LINK_GBS),
                 topo_hypercube(4, LINK_GBS), topo_torus(4, 4, LINK_GBS / 2)):
        quads = topo.degree() if topo.link_gbs == LINK_GBS else topo.degree() / 2
        fits = "yes" if quads <= FREE_QUADS_PER_DIE else "no (needs %g quads)" % quads
        s = layer_sync_s(topo, hidden * 2)
        rows.append([topo.name, str(topo.degree()), f1(topo.link_gbs), fits, str(topo.diameter()),
                     f1(topo.bisection_gbs()), f2(s * 1e6), f2(61 * s * 1e3)])
    return table(["Topology", "Links per die", "GB/s per link", "Fits 3 free quads", "Diameter (hops)",
                  "Bisection GB/s", "Per-layer sync us", "61 layers ms/token"], rows)


def t_hop_sweep() -> str:
    rows = []
    for hop_ns in (100, 250, 500, 1000):
        r = [f"{hop_ns} ns"]
        for topo in (topo_chain(16, LINK_GBS), topo_ring(16, LINK_GBS), topo_moebius(16, LINK_GBS)):
            r.append(f2(61 * layer_sync_s(topo, 7168 * 2, hop_ns * 1e-9) * 1e3))
        rows.append(r)
    return table(["Hop latency", "Daisy chain 16 ms/tok", "Ring 16 ms/tok", "Ring + chords ms/tok"], rows)


def t_roster() -> str:
    rows = []
    for m in MODELS:
        pub = f"{m.published_total_b:g} / {m.published_active_b:g}" if m.published_total_b else "not published"
        rows.append([m.name, str(m.layers), f"{m.moe_layers} x {m.experts} ({m.active}+{m.shared} used)" if m.experts else "dense",
                     m.attn, f1(m.total_params() / 1e9), f1(m.active_params() / 1e9), pub,
                     f1(m.routed_params() / m.total_params() * 100) if m.experts else "0.0",
                     f0(m.kv_bytes_per_token() / 1024), m.source])
    return table(["Model", "Layers", "Experts", "Attention", "Params B (from dims)", "Active B (from dims)",
                  "Published total / active B", "Routed share %", "KV KiB per token (q8_0)", "Dims source"], rows)


def t_footprint() -> str:
    rows = []
    fmts = ["Q8_0", "Q6_K", "IQ4_XS", "IQ3_XXS", "IQ2_XS", "CPTC-2b"]
    for m in MODELS:
        r = [m.name]
        for f in fmts:
            fb = footprint_bytes(m, f) / GiB
            fit = "" if fb <= POOL_GIB else " (no fit)"
            r.append(f0(fb) + fit)
        rows.append(r)
    return table(["Model (footprint GiB: spine at Q8_0, or Q6_K where the model says so; FFN at the column format)"] + [f"FFN {f}" for f in fmts], rows)


def t_kv() -> str:
    rows = []
    for m in MODELS:
        if m.experts == 0:
            continue
        r = [m.name, f1(m.kv_bytes_per_token() / 1024)]
        for f in ("IQ4_XS", "IQ2_XS", "CPTC-2b"):
            free = POOL_GIB - footprint_bytes(m, f) / GiB
            toks = kv_tokens_fit(m, f)
            r.append(f"{f0(max(0, free))} GiB = {toks / 1e6:,.1f} M tokens" if free > 0 else "no fit")
        rows.append(r)
    return table(["Model", "KV KiB/token", "Free after IQ4_XS", "Free after IQ2_XS", "Free after CPTC-2b"], rows)


def by_name(prefix: str) -> Model:
    return next(m for m in MODELS if m.name.startswith(prefix))


def t_capacity_2bit() -> str:
    rows = []
    k2 = by_name("Kimi K2.5")
    k3 = by_name("Kimi K3.1")
    for f in ("IQ4_XS", "IQ3_XXS", "IQ2_XS", "CPTC-2b"):
        fb = footprint_bytes(k2, f) / GiB
        eff_bpw = footprint_bytes(k2, f) * 8 / k2.total_params()
        max_params = POOL_GIB * GiB * 8 / eff_bpw / 1e12
        k3fb = footprint_bytes(k3, f) / GiB
        rows.append([f, f2(bpw(f, k2.hidden)), f2(eff_bpw), f0(fb), f"{POOL_GIB / fb:.2f}",
                     f2(max_params), f0(k3fb) + ("" if k3fb <= POOL_GIB else " (no fit)")])
    return table(["Expert format", "Expert bpw", "Whole-model bpw (Kimi K2.5, spine Q8_0)", "Kimi K2.5 GiB",
                  "Copies of Kimi K2.5 in 1 TiB", "Largest MoE that fits, T params", "Kimi K3.1 Pro GiB (Q6_K spine)"], rows)


K3_FORMATS = ("UD-IQ1_S", "CPTC-2b", "IQ2_XS", "IQ3_XXS", "MXFP4")


def t_k3_fit() -> str:
    k3 = by_name("Kimi K3.1")
    rows = []
    for f in K3_FORMATS:
        fp = footprint_bytes(k3, f)
        r = [f, f2(bpw(f, k3.expert_in)), f0(fp / GB), f0(fp / GiB), f1(active_bytes_per_token(k3, f) / GB)]
        for cl in ALL_CLUSTERS:
            pool = cl.pool_gib() * GiB
            r.append("fits, %s GiB free" % f0((pool - fp) / GiB) if fp <= pool else "%s GiB overflow" % f0((fp - pool) / GiB))
        rows.append(r)
    return table(["Expert format (spine Q6_K)", "Expert bpw", "Footprint GB", "Footprint GiB", "Active GB per token"]
                 + [f"{cl.dies} dies x {cl.sticks_per_die} stick(s) = {cl.pool_gib()} GiB" for cl in ALL_CLUSTERS], rows)


def t_k3_throughput() -> str:
    k3 = by_name("Kimi K3.1")
    host = "Strix Halo 128 GB box"
    rows = []
    for cl in ALL_CLUSTERS:
        for f in K3_FORMATS:
            d = overflow_decode_ms(k3, cl, f, host, 8192)
            mt = mtp_tok_s(d["total_ms"], k3, MTP_ACCEPT_MEAS["GLM-5.3-Flash exact MTP alone, temp 0"])
            t1 = prefill_tok_s(k3, cl, Tier("t1", f, tier1_mac_per_s, 4, False, False), host) if d["overflow_gib"] == 0 else None
            t3 = Tier("t3", f, lambda mts: tier3_mac_per_s(), None, True, True)
            p3 = prefill_tok_s(k3, cl, t3, host) if d["overflow_gib"] == 0 else None
            rows.append([f"{cl.dies}x{cl.sticks_per_die}", f, f0(footprint_bytes(k3, f) / GiB),
                         f0(d["overflow_gib"]) if d["overflow_gib"] else "0",
                         f2(d["pool_ms"]), f2(d["nvme_ms"]), f2(d["spine_ms"]), f2(d["sync_ms"] + d["link_ms"]),
                         f1(d["tok_s"]), f1(mt), f0(t1["tok_s"]) if t1 else "-", f0(p3["tok_s"]) if p3 else "-"])
    return table(["Dies x sticks", "Experts", "GiB", "NVMe overflow GiB", "pool ms", "NVMe ms", "host spine+KV ms",
                  "sync+link ms", "K=1 tok/s", f"MTP K={MTP_K} tok/s (a=0.84)", "Prefill Tier 1 tok/s", "Prefill Tier 3 tok/s"], rows)


def t_k3_context() -> str:
    k3 = by_name("Kimi K3.1")
    dense_like = Model("same model with dense GQA attention in all 93 layers (contrast)", layers=93, hidden=7168,
                       vocab=163840, moe_layers=92, experts=896, active=16, shared=2, expert_inter=3072, expert_in=3584,
                       dense_layers=1, dense_inter=18432, attn="GQA", q_heads=96, kv_heads=8, head_dim=128,
                       attn_extra_per_layer=250_000_000, spine_fmt="Q6_K")
    cl = CLUSTERS[1]
    rows = []
    for ctx in (8192, 131072, 1_000_000):
        r = [f"{ctx:,}"]
        for m in (k3, dense_like):
            kv_gib = ctx * m.kv_bytes_per_token() / GiB
            d = decode_ms(m, cl, "CPTC-2b", "Strix Halo 128 GB box", ctx, "host")
            e = decode_ms(m, cl, "CPTC-2b", None, ctx, "fpga")
            r += [f1(kv_gib), f1(d["tok_s"]) + ("" if d["fits"] else " (no fit)"), f1(e["tok_s"]) + ("" if e["fits"] else " (no fit)")]
        rows.append(r)
    return table(["Context", "K3.1 KV GiB (23 DSA layers)", "K3.1 tok/s, Strix Halo host", "K3.1 tok/s, pool attention",
                  "dense-GQA KV GiB", "dense tok/s, host", "dense tok/s, pool"], rows)


def t_k3_path() -> str:
    """What it takes to reach the owner's 10 to 20 tok/s on Kimi K3.1 Pro: more channels, a lighter spine, MTP."""
    k3 = by_name("Kimi K3.1")
    rows = []
    for dies in (16, 24, 32):
        cl = Cluster(f"{dies} x XCKU5P, 1 stick per die", dies, 1, SINGLE_SLOT_MTS)
        for spine in ("Q6_K", "Q4_K_M"):
            m = Model(**{**k3.__dict__, "spine_fmt": spine})
            d = decode_ms(m, cl, "CPTC-2b", None, 8192, "fpga")
            mt = mtp_tok_s(d["total_ms"], m, MTP_ACCEPT_MEAS["GLM-5.3-Flash exact MTP alone, temp 0"])
            rows.append([str(dies), f0(cl.pool_gib()), f1(cl.cluster_sustained()), spine,
                         f1(active_bytes_per_token(m, "CPTC-2b") / GB), f0(footprint_bytes(m, "CPTC-2b") / GiB),
                         f1(d["tok_s"]), f1(mt)])
    return table(["Dies (1 stick each)", "Pool GiB", "Sustained GB/s", "Spine format", "GB per token (CPTC-2b experts)",
                  "Footprint GiB", "K=1 tok/s, pool attention", f"MTP K={MTP_K} tok/s"], rows)


def t_k3_spark() -> str:
    k3 = by_name("Kimi K3.1")
    cl16 = CLUSTERS[1]
    rows = [
        ["Measured DGX Spark, 128 GB, SSD-bound", f0(SPARK_K3_FILE_GB), f1(SPARK_K3_GB_PER_TOKEN), f2(SPARK_K3_TOK_S), "[measured]"],
        ["Spark RAM-resident ceiling (273 GB/s / 44 GB)", f0(SPARK_K3_FILE_GB), f1(SPARK_K3_GB_PER_TOKEN), f2(SPARK_GBS / SPARK_K3_GB_PER_TOKEN), "arithmetic; the ledger rounds it to 4 to 6"],
        ["Model, UD-IQ1_S, 16 dies, Strix Halo host", f0(footprint_bytes(k3, "UD-IQ1_S") / GB), f1(active_bytes_per_token(k3, "UD-IQ1_S") / GB),
         f2(decode_ms(k3, cl16, "UD-IQ1_S", "Strix Halo 128 GB box", 8192)["tok_s"]), "this script"],
    ]
    return table(["Case", "File GB", "GB per token", "tok/s", "Source"], rows)


def t_formats() -> str:
    rows = []
    for f, (b, note, src) in FORMATS.items():
        b_eff = bpw(f, 7168)
        rows.append([f, f2(b_eff), f2(IQ4_XS_BPW / b_eff), note, src])
    return table(["Format", "bpw (row 7168)", "Bandwidth multiplier vs IQ4_XS", "Quality evidence", "Evidence class"], rows)


def t_effective_bw() -> str:
    rows = []
    for cl in CLUSTERS:
        for f in ("IQ4_XS", "IQ3_XXS", "IQ2_XS", "CPTC-2b"):
            mult = IQ4_XS_BPW / bpw(f, 7168)
            rows.append([cl.name, f, f1(cl.cluster_sustained()), f2(mult), f1(cl.cluster_sustained() * mult)])
    return table(["Configuration", "Expert format", "Sustained GB/s", "x", "IQ4_XS-equivalent GB/s"], rows)


def t_decoders() -> str:
    rows = []
    for cl in CLUSTERS:
        g = cl.per_die_sustained()
        u = ui_clk_mhz(cl.mts)
        a = iq2xxs_decoders_needed(g, u)
        c = cptc_decoders_needed(g, u)
        rows.append([cl.name, f1(g), f0(u), f1(a["weights_per_clk"]), f1(a["lookups_per_clk"]), str(a["brams"]),
                     f1(a["bram_pct"]), f1(c["weights_per_clk"]), str(c["decoders"]), f0(c["luts"]), f1(c["lut_pct"])])
    return table(["Configuration", "Wire GB/s per die", "ui_clk MHz", "IQ2_XXS weights/clk", "grid lookups/clk",
                  "RAMB36 needed", "% of 480", "CPTC weights/clk", "trellis decoders", "LUTs (24 each)", "% of LUTs"], rows)


def _decode_rows(attention_on: str, host: str, ctx: int) -> list[list[str]]:
    rows = []
    for cl in CLUSTERS:
        for m in MODELS:
            for tier in TIERS:
                d = decode_ms(m, cl, tier.expert_fmt, host, ctx, attention_on)
                fit = "" if d["fits_host"] else " (spine + KV exceed host memory)"
                pool_fit = "" if d["fits_pool"] else " (weights exceed the pool: not runnable)"
                mt_s = f1(mtp_tok_s(d["total_ms"], m, MTP_ACCEPT_MEAS["GLM-5.3-Flash exact MTP alone, temp 0"])) if tier.mtp else "-"
                p = prefill_tok_s(m, cl, tier, host if attention_on == "host" else None, ctx=ctx)
                rows.append([f"{cl.dies}x", m.name, tier.name.split(":")[0], tier.expert_fmt,
                             f0(footprint_bytes(m, tier.expert_fmt) / GiB),
                             f2(d["pool_ms"]) + pool_fit, f2(d["sync_ms"]), f2(d["spine_ms"]) + fit, f2(d["link_ms"]),
                             f1(d["tok_s"]), mt_s, f0(p["tok_s"]), f"{p['bound']} (K={p['k']})"])
    return rows


def t_decode_host(host: str = "RTX 3090/4090 24 GB", ctx: int = 8192) -> str:
    return table(["Dies", "Model", "Tier", "Experts", "GiB", "pool ms", "sync ms", "host spine+KV ms", "link ms",
                  "K=1 tok/s", f"MTP K={MTP_K} tok/s (a=0.84)", "Prefill tok/s (512 chunk)", "Prefill bound"],
                 _decode_rows("host", host, ctx))


def t_decode_fpga(ctx: int = 8192) -> str:
    return table(["Dies", "Model", "Tier", "Experts", "GiB", "pool ms", "sync ms", "pool spine+KV ms", "link ms",
                  "K=1 tok/s", f"MTP K={MTP_K} tok/s (a=0.84)", "Prefill tok/s (512 chunk)", "Prefill bound"],
                 _decode_rows("fpga", "RTX 3090/4090 24 GB", ctx))


def t_placement() -> str:
    rows = []
    host = "RTX 3090/4090 24 GB"
    for cl in CLUSTERS:
        for m in MODELS:
            if m.experts == 0:
                continue
            a = decode_ms(m, cl, "IQ4_XS", host, 8192, "host", "sliced")
            b = decode_ms(m, cl, "IQ4_XS", host, 8192, "host", "per-die")
            rows.append([f"{cl.dies}x", m.name, f2(expected_max_load(m.active, cl.dies)),
                         f2(m.active / cl.dies), f2(a["pool_ms"]), f2(b["pool_ms"]), f1(a["tok_s"]), f1(b["tok_s"])])
    return table(["Dies", "Model", "E[busiest die experts/layer] whole-expert", "experts/die/layer sliced",
                  "pool ms sliced", "pool ms whole-expert", "tok/s sliced", "tok/s whole-expert"], rows)


def t_mtp_moe() -> str:
    rows = []
    for name, a in MTP_ACCEPT_MEAS.items():
        for m in (by_name("Kimi K2.5"), MODELS[-1]):
            f = mtp_step_factor(m)
            rows.append([name, m.name, f2(a), f2(mtp_tokens_per_step(a)), f2(f), f2(mtp_tokens_per_step(a) / (f + MTP_K / m.layers))])
    return table(["Acceptance source", "Model", "a", f"tokens/step K={MTP_K}", "step cost factor", "net speedup"], rows)


def t_prefill_k() -> str:
    rows = []
    m = by_name("Kimi K2.5")
    for cl in CLUSTERS:
        for tier in TIERS:
            p = prefill_tok_s(m, cl, tier)
            rows.append([f"{cl.dies}x", tier.name.split(":")[0], str(p["k"]), str(p["passes"]),
                         f2(p["stream_s"]), f2(p["compute_s"]), f2(p["host_s"]), f0(p["tok_s"]), p["bound"]])
    return table(["Dies", "Tier (Kimi K2.5, 512-token chunk, 3090 host)", "K per pass", "passes", "stream s", "compute s", "host s", "tok/s", "bound"], rows)


def t_context_sweep() -> str:
    rows = []
    m = by_name("Kimi K2.5")
    cl = CLUSTERS[1]
    for ctx in (8192, 131072, 1_000_000):
        r = [f"{ctx:,}"]
        for host in HOSTS:
            d = decode_ms(m, cl, "IQ4_XS", host, ctx, "host")
            r.append(f1(d["tok_s"]) + ("" if d["fits"] else " (no fit)"))
        d = decode_ms(m, cl, "IQ4_XS", None, ctx, "fpga")
        r.append(f1(d["tok_s"]) + ("" if d["fits"] else " (no fit)"))
        rows.append(r)
    return table(["Context tokens (Kimi K2.5, IQ4_XS, 16 dies)"] + [f"{h} tok/s" for h in HOSTS] + ["FPGA-sharded attention tok/s"], rows)


def t_mtp() -> str:
    rows = []
    for name, a in MTP_ACCEPT_MEAS.items():
        rows.append([name, f2(a)] + [f2(mtp_tokens_per_step(a, k)) for k in (1, 2, 3, 4)])
    return table(["Acceptance source", "a", "tokens/step K=1", "K=2", "K=3", "K=4"], rows)


def t_hosts() -> str:
    return table(["Host partner", "DRAM GB/s", "TFLOP/s used", "Memory for spine + KV GB", "Source"],
                 [[h, f1(v[0]), f1(v[1]), f0(v[2]), v[3]] for h, v in HOSTS.items()])


def t_compute() -> str:
    rows = []
    for cl in CLUSTERS:
        t1 = tier1_mac_per_s(cl.mts)
        t3 = tier3_mac_per_s()
        rows.append([cl.name, f0(ui_clk_mhz(cl.mts)), f1(t1 / 1e9), f2(2 * t1 * cl.dies / 1e12),
                     f2(t3 / 1e12), f2(2 * t3 * cl.dies / 1e12)])
    return table(["Configuration", "ui_clk MHz", "Tier 1 GMAC/s per die", "Tier 1 cluster TOPS",
                  "Tier 3 TMAC/s per die", "Tier 3 cluster TOPS"], rows)


def t_calibration() -> str:
    peak = peak_gbs(BENCH_MTS, BENCH_BUS_BYTES)
    sus = sustained_gbs(BENCH_MTS, BENCH_BUS_BYTES)
    gflops = BENCH_K4_CALL_GBS_MEAS * (2 * 256 / IQ4_XS_BYTES_PER_256) * 4
    rows = [
        ["Bench peak GB/s (2666 MT/s x 4 B)", f2(peak), f2(BENCH_UI_CLK_HZ * BENCH_BEAT_BYTES / GB), "ui_clk x 32 B"],
        ["Stream floor (fraction of peak = beats/cycle)", f"{SUSTAINED_FRAC:.4f}", f"{0.925:.3f}", "H4 stream"],
        ["Sustained GB/s", f2(sus), f2(BENCH_STREAM_GBS_MEAS), "H4 stream"],
        ["K=4 GFLOP/s at the measured 9.67 GB/s call rate", f1(gflops), f1(BENCH_K4_GFLOPS_MEAS), "m2-step1-measurements.md"],
    ]
    return table(["Quantity", "Model", "Measured", "Where"], rows)


TABLES = {
    "calibration": t_calibration, "hardware": t_hardware, "compute": t_compute, "topology": t_topology,
    "hop_sweep": t_hop_sweep, "roster": t_roster, "footprint": t_footprint, "kv": t_kv,
    "capacity_2bit": t_capacity_2bit, "formats": t_formats, "effective_bw": t_effective_bw,
    "decoders": t_decoders, "hosts": t_hosts, "mtp": t_mtp, "decode_host": t_decode_host,
    "decode_fpga": t_decode_fpga, "context_sweep": t_context_sweep, "placement": t_placement,
    "mtp_moe": t_mtp_moe, "prefill_k": t_prefill_k, "k3_fit": t_k3_fit, "k3_throughput": t_k3_throughput,
    "k3_context": t_k3_context, "k3_spark": t_k3_spark, "k3_path": t_k3_path,
}

BLOCK_RE = re.compile(r"<!-- TABLE:(\w+) -->.*?<!-- /TABLE -->", re.S)


def render_doc(text: str) -> str:
    def sub(mo):
        name = mo.group(1)
        if name not in TABLES:
            raise KeyError(f"no table named {name}")
        return f"<!-- TABLE:{name} -->\n{TABLES[name]()}\n<!-- /TABLE -->"
    return BLOCK_RE.sub(sub, text)


# ----------------------------------------------------------------------------------------------
# 4. Tests (calibration proofs)
# ----------------------------------------------------------------------------------------------


class Proofs(unittest.TestCase):
    def test_bench_peak_matches_ui_clk_arithmetic(self):
        self.assertAlmostEqual(peak_gbs(BENCH_MTS, BENCH_BUS_BYTES), 10.664, places=3)
        self.assertAlmostEqual(BENCH_UI_CLK_HZ * BENCH_BEAT_BYTES / GB, 10.664, places=3)

    def test_stream_floor_matches_measured(self):
        self.assertAlmostEqual(SUSTAINED_FRAC, 0.925, places=3)
        self.assertAlmostEqual(sustained_gbs(BENCH_MTS, BENCH_BUS_BYTES), BENCH_STREAM_GBS_MEAS, delta=0.01)

    def test_k4_gflops_matches_measured(self):
        flop_per_byte_per_col = 2 * 256 / IQ4_XS_BYTES_PER_256   # 3.765
        self.assertAlmostEqual(BENCH_K4_CALL_GBS_MEAS * flop_per_byte_per_col * 4, BENCH_K4_GFLOPS_MEAS, delta=0.1)

    def test_optional_m2_cycle_model_agrees(self):
        """If the M2 cycle model is on the path (fwe-hw branches), its constants must match ours."""
        import importlib.util
        import os
        here = os.path.dirname(os.path.abspath(__file__))
        cand = os.path.join(here, "..", "..", "model", "m2_cycle_model.py")
        if not os.path.exists(cand):
            self.skipTest("m2_cycle_model.py not in this checkout")
        spec = importlib.util.spec_from_file_location("m2", cand)
        m2 = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(m2)
        self.assertAlmostEqual(m2.stream_floor_bpc(), SUSTAINED_FRAC, places=6)
        self.assertAlmostEqual(m2.STREAM_GBS, BENCH_STREAM_GBS_MEAS, places=6)
        self.assertAlmostEqual(m2.F_CLK * m2.BEAT_BYTES / GB, peak_gbs(BENCH_MTS, BENCH_BUS_BYTES), places=2)

    def test_dimm_rates_from_vivado(self):
        self.assertAlmostEqual(peak_gbs(SINGLE_SLOT_MTS, 8), 19.2, places=3)
        self.assertAlmostEqual(peak_gbs(DUAL_SLOT_MTS, 8), 17.064, places=3)
        self.assertAlmostEqual(ui_clk_mhz(SINGLE_SLOT_MTS) * AXI_BYTES_512 * 1e6 / GB, 19.2, places=3)

    def test_pool_is_one_tib(self):
        for cl in CLUSTERS:
            self.assertEqual(cl.pool_gib(), 1024)

    def test_param_counts_match_published(self):
        for m in MODELS:
            if not m.published_total_b:
                continue
            self.assertLess(abs(m.total_params() / 1e9 - m.published_total_b) / m.published_total_b, 0.04, m.name)
            if not m.dims_note:   # fitted rosters only promise the total
                self.assertLess(abs(m.active_params() / 1e9 - m.published_active_b) / m.published_active_b, 0.12, m.name)

    def test_glm_flash_record_size_matches_measured(self):
        g = next(m for m in MODELS if m.name.startswith("GLM-5.3"))
        rec_mb = g.expert_params() * bpw("Q4_K_M", g.hidden) / 8 / 1e6
        self.assertTrue(12 <= rec_mb <= 18, rec_mb)   # measured 15-18 MB records at the Q4 mix

    def test_cptc_bpw_from_codec_layout(self):
        self.assertAlmostEqual(bpw("CPTC-2b", 7168), 1824 * 8 / 7168, places=6)
        self.assertAlmostEqual(bpw("CPTC-2b", 2048), 544 * 8 / 2048, places=6)
        self.assertGreater(bpw("CPTC-2b", 7168), 2.0)

    def test_max_load_limits(self):
        self.assertEqual(expected_max_load(8, 1), 8.0)
        self.assertAlmostEqual(expected_max_load(1, 16), 1.0)
        self.assertGreater(expected_max_load(8, 16), 1.5)
        self.assertLess(expected_max_load(8, 16), 3.0)

    def test_topologies(self):
        self.assertEqual(topo_chain(16, 1).diameter(), 15)
        self.assertEqual(topo_ring(16, 1).diameter(), 8)
        self.assertEqual(topo_moebius(16, 1).diameter(), 4)
        self.assertEqual(topo_moebius(16, 1).degree(), 3)
        self.assertEqual(topo_hypercube(3, 1).diameter(), 3)
        self.assertEqual(topo_hypercube(4, 1).degree(), 4)
        self.assertEqual(topo_torus(4, 4, 1).diameter(), 4)
        self.assertEqual(topo_torus(4, 4, 1).degree(), 4)

    def test_mtp_limits(self):
        self.assertAlmostEqual(mtp_tokens_per_step(0.0, 3), 1.0)
        self.assertAlmostEqual(mtp_tokens_per_step(1.0, 3), 4.0)
        self.assertAlmostEqual(mtp_tokens_per_step(0.5, 1), 1.5)

    def test_dense_model_reads_everything(self):
        llama = MODELS[-1]
        self.assertEqual(llama.routed_params(), 0)
        self.assertAlmostEqual(active_bytes_per_token(llama, "IQ4_XS") / footprint_bytes(llama, "IQ4_XS"), 1.0, delta=0.02)
        cl = CLUSTERS[1]
        pool = pool_bytes_per_token(llama, cl, "IQ4_XS", "sliced") * cl.dies
        self.assertAlmostEqual(pool / (llama.dense_ffn_params() * IQ4_XS_BPW / 8), 1.0, places=6)

    def test_sliced_placement_is_balanced(self):
        k2 = by_name("Kimi K2.5")
        cl = CLUSTERS[1]
        sliced = pool_bytes_per_token(k2, cl, "IQ4_XS", "sliced")
        whole = pool_bytes_per_token(k2, cl, "IQ4_XS", "per-die")
        self.assertGreater(whole / sliced, 2.0)
        ideal = k2.moe_layers * k2.active * k2.expert_params() * IQ4_XS_BPW / 8 / cl.dies
        self.assertAlmostEqual(sliced, ideal + k2.dense_ffn_params() * IQ4_XS_BPW / 8 / cl.dies, places=3)

    def test_expected_distinct_limits(self):
        self.assertAlmostEqual(expected_distinct(1, 384), 1.0)
        self.assertLess(expected_distinct(32, 384), 32)
        self.assertGreater(expected_distinct(4096, 384), 383.9)

    def test_mtp_on_moe_uses_measured_column_cost(self):
        k2 = by_name("Kimi K2.5")
        self.assertAlmostEqual(mtp_step_factor(k2, 3), 1 + 3 * 0.61)
        self.assertAlmostEqual(mtp_step_factor(MODELS[-1], 3), BENCH_K4_VS_K1_ENGINE)

    def test_k_capped_prefill_ratio(self):
        """Dense: a K=4 stream-bound pass serves 4 columns for one weight read, so pool-side prefill is
        4 x decode. MoE with 384 experts and 8 active: 4 columns touch ~30 distinct experts, so the pool-side
        gain is only 32/30.4 = 1.05x per pass, i.e. prefill is far below 4 x decode."""
        cl = CLUSTERS[1]
        t = TIERS[0]
        llama = MODELS[-1]
        p = prefill_tok_s(llama, cl, t, chunk=4)
        d = decode_ms(llama, cl, t.expert_fmt, "RTX 3090/4090 24 GB", 8192, "host")
        self.assertAlmostEqual((4 / p["stream_s"]) / (1e3 / d["pool_ms"]), 4.0, places=6)
        k2 = by_name("Kimi K2.5")
        p = prefill_tok_s(k2, cl, t, chunk=4)
        d = decode_ms(k2, cl, t.expert_fmt, "RTX 3090/4090 24 GB", 8192, "host")
        ratio = (4 / p["stream_s"]) / (1e3 / d["pool_ms"])
        self.assertGreater(ratio, 1.0)
        self.assertLess(ratio, 1.2)   # 32 / 30.4 = 1.05 on the experts; the one dense FFN layer is shared by all 4 columns

    def test_render_doc_fills_every_block(self):
        src = "x\n<!-- TABLE:hosts -->\n<!-- /TABLE -->\ny\n<!-- TABLE:mtp -->\nold\n<!-- /TABLE -->\n"
        out = render_doc(src)
        self.assertEqual(out.count("<!-- TABLE:"), 2)
        self.assertIn(t_hosts(), out)
        self.assertIn(t_mtp(), out)
        self.assertNotIn("old", out)
        self.assertEqual(render_doc(out), out)

    def test_k3_fit_is_consistent_with_spark_measurements(self):
        """The UD-IQ1_S bpw is fitted to the 594 GB file, so the file-size check is a consistency check of the
        fit; the bytes-per-token and active-parameter checks are the independent ones."""
        k3 = by_name("Kimi K3.1")
        self.assertLess(abs(footprint_bytes(k3, "UD-IQ1_S") / GB - SPARK_K3_FILE_GB) / SPARK_K3_FILE_GB, 0.05)
        self.assertLess(abs(active_bytes_per_token(k3, "UD-IQ1_S") / GB - SPARK_K3_GB_PER_TOKEN) / SPARK_K3_GB_PER_TOKEN, 0.15)
        self.assertLess(abs(k3.active_params() / 1e9 - 104) / 104, 0.10)
        ceiling = SPARK_GBS / SPARK_K3_GB_PER_TOKEN
        self.assertTrue(4.0 <= ceiling <= 7.0, ceiling)        # ledger: "physical ceiling ~4-6 tok/s"
        self.assertLess(SPARK_K3_TOK_S, ceiling)

    def test_k3_mxfp4_needs_two_tib(self):
        k3 = by_name("Kimi K3.1")
        fp = footprint_bytes(k3, "MXFP4")
        self.assertGreater(fp, POOL_GIB * GiB)
        self.assertLess(fp, CLUSTER_2TIB.pool_gib() * GiB)
        self.assertLess(footprint_bytes(k3, "IQ2_XS"), POOL_GIB * GiB)

    def test_overflow_moves_bytes_rather_than_adding(self):
        k3 = by_name("Kimi K3.1")
        cl = CLUSTERS[1]
        d = decode_ms(k3, cl, "MXFP4", "Strix Halo 128 GB box", 8192, "host")
        o = overflow_decode_ms(k3, cl, "MXFP4", "Strix Halo 128 GB box", 8192)
        self.assertGreater(o["overflow_gib"], 0)
        self.assertLess(o["pool_ms"], d["pool_ms"])
        self.assertGreater(o["total_ms"], d["total_ms"])

    def test_topology_scales_with_dies(self):
        self.assertEqual(Cluster("x", 24, 1, SINGLE_SLOT_MTS).topology().n, 24)
        self.assertEqual(Cluster("x", 32, 1, SINGLE_SLOT_MTS).topology().degree(), 3)

    def test_tables_render(self):
        for name, fn in TABLES.items():
            txt = fn()
            self.assertTrue(txt.startswith("| "), name)
            widths = {len(l.split("|")) for l in txt.splitlines()}
            self.assertEqual(len(widths), 1, f"{name}: ragged table")


def main(argv: list[str]) -> int:
    if len(argv) < 2 or argv[1] == "tables":
        for name, fn in TABLES.items():
            print(f"\n### {name}\n\n{fn()}")
        return 0
    if argv[1] == "test":
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(Proofs)
        res = unittest.TextTestRunner(verbosity=2).run(suite)
        return 0 if res.wasSuccessful() else 1
    if argv[1] in ("write", "check"):
        path = argv[2]
        with open(path) as fh:
            text = fh.read()
        new = render_doc(text)
        if argv[1] == "write":
            with open(path, "w") as fh:
                fh.write(new)
            print(f"wrote {path}")
            return 0
        if new != text:
            print("doc tables differ from generator output")
            return 1
        print("doc tables match")
        return 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
