#!/usr/bin/env python3
"""Per-decode-token memory read budget of Qwen3.8-27B (qwen35 hybrid) vs context length.
Weight bytes are taken from the IQ4_XS GGUF (blocks 0-63 + output.weight, measured with gguf-py).
GPL-3.0-only."""
W_MAIN = 13_444_581_376          # bytes read per token by the main path (IQ4_XS file)
W_OUT = 874_086_400              # output.weight (Q5_K) included in W_MAIN
N_FULL, N_LIN = 16, 48           # full-attention / Gated DeltaNet layers (full_attention_interval 4)
NKV, DH = 4, 256
KV_TOK = {"f16": N_FULL * 2 * NKV * DH * 2, "q8_0": N_FULL * 2 * NKV * DH * 34 // 32,
          "q4_0": N_FULL * 2 * NKV * DH * 18 // 32}
STATE = N_LIN * 48 * 128 * 128 * 4    # DeltaNet recurrent state, f32, read + written each token
print("ctx,kv_type,kv_bytes_per_token,weights,deltanet_state_rw,kv_share,ms_at_62GBps,tok_s_at_62GBps")
for ctx in (4096, 8192, 32768, 131072, 262144):
    for t, b in KV_TOK.items():
        kv = ctx * b
        tot = W_MAIN + kv + 2 * STATE
        print(f"{ctx},{t},{kv},{W_MAIN},{2*STATE},{kv/tot:.3f},{tot/62e9*1e3:.1f},{62e9/tot:.2f}")
