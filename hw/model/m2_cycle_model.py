#!/usr/bin/env python3
"""M2 cycle model: K=64 packed-DSP dot core on the KU5P resident slice.

Validates against milestone-1 measurements, then predicts milestone 2.
All measured constants carry their source. Run: python3 m2_cycle_model.py

Geometry (Qwen3.8-27B, from docs/m1-rtl-architecture.md and the model):
  64 layers, FFN = gate 17408x5120, up 17408x5120, down 5120x17408.
  Prefill chunk = MAX_BATCH_COLUMNS tokens; each weight byte feeds K dots.

Formats: IQ4_XS weights = 136 B per 256 weights (60.24 useful weights per
32 B beat); Q8_K activations repacked to 1 B + 1/256 fp32 scale = 1.0156 B.
"""

F_CLK = 333.25e6                 # ui_clk (m4-mig-efficiency.md)
BEAT_BYTES = 32
DDR4_PEAK = F_CLK * BEAT_BYTES   # 10.664 GB/s
W_PER_BEAT = 256 / 136 * 32      # 60.235 useful IQ4_XS weights per beat
FL_PER_BYTE_PER_COL = 2 * W_PER_BEAT / 32  # 3.765 FLOP/B/column (find-the-win §2)

# --- measured anchors -------------------------------------------------------
STREAM_BPC = 0.925               # M4 pure 1 GiB stream (m4 doc)
STREAM_GBS = 9.86
REFRESH_FRAC = 0.0543            # M4 counters: physical DRAM floor
DQS_FRAC = 0.0028
OTHER_FRAC = 0.0177
K4_CALL_GBS = 9.67               # M4 H4 ffn_up K=4 (0.907 beats/cycle)
K4_CALL_US = 638.0               # same call, engine time
K4_CALL_MB = 6.163               # inferred 638.0 us * 9.67 GB/s

TILE_ROWS_GATE = 2088            # share-0.12 calls CSV, pre-M4 bitstream
TILE_ENGINE_US = 731.9           # ffn_gate fpga K=4 engine_ns / 1000
TILE_TOTAL_US = 835.8            # total_ns incl. DMA + host: +14.2% overhead
TILE_BYTES = TILE_ROWS_GATE * (5120 * 136 / 256 + 0)  # 5.415 MB weight range

CPU_K64_TFLOPS = 0.923           # bench-cpu K=64, 16 threads (m2-step1)
FFN_MS_TOK = 44.01               # chat 293 tok cpu_iq4xs, M4 engine GPU-only
FFN_MS_TOK_MED = 44.51           # medium 1768 tok
TOTAL_MS_TOK = 1000 / 11.14      # chat prefill, same runs
TOTAL_MS_TOK_MED = 1000 / 10.76
M1_SHARE = 0.12
M1_WALL_CHAT = 38.91             # s5_m4fix fpga12 fpga_split ms/tok
M1_WAIT_CHAT = 0.22
M1_WALL_MED = 39.93
M1_TILE_GFLS_PRE_M4 = 117.0      # 5.415 MB / 731.9 us * 15.06 FLOP/B

# --- model constants --------------------------------------------------------
LAYERS = 64
IN_FFN = 5120
OUT_FFN = 17408
FFN_FLOP_TOK = 3 * 2 * OUT_FFN * IN_FFN * LAYERS          # 34.27 GFLOP
FFN_WBYTES = 3 * OUT_FFN * IN_FFN * 136 / 256 * LAYERS    # 9.086 GB (IQ4_XS)
ACT_BPW = 1 + 4 / 256                                     # repacked Q8_K
RESIDENT_GB = 2.13                                        # weight region end 0x7EF0_0000
H2C_GBS = 2.3                                             # find-the-win §2 (char device)
C2H_GBS = 2.5                                             # assumed at MB scale (open)
JOIN_MS_TOK = 0.2                                         # measured split-path join cost
TILE_OVH = TILE_TOTAL_US / TILE_ENGINE_US - 1             # 14.2% per-tile overhead


def stream_floor_bpc():
    return 1 - REFRESH_FRAC - DQS_FRAC - OTHER_FRAC


def validate():
    print("== validation against milestone-1 measurements ==")
    rows = []
    rows.append(("M4 pure stream beats/cycle (floor arithmetic)", stream_floor_bpc(), STREAM_BPC))
    # pre-M4 share-0.12 tile rate: 5.415 MB re-streamed per K=4 tile
    pred = TILE_BYTES * FL_PER_BYTE_PER_COL * 4 / (TILE_ENGINE_US * 1e-6) / 1e9
    rows.append(("pre-M4 K=4 tile GFLOP/s (engine only)", round(pred, 1), M1_TILE_GFLS_PRE_M4))

    # M1 system wall at share 0.12, K=4 tiles, M4 stream: per-tile time =
    # engine (stream) + 14.2% per-tile overhead; DMA on top; per-layer sync.
    tiles_per_chunk = 8                                             # 32 cols / K=4
    card_chunk_ms = 0.0
    for shape_rows, in_dim, n_mat in ((TILE_ROWS_GATE, IN_FFN, 2), (612, OUT_FFN, 1)):
        wb = shape_rows * in_dim * 136 / 256
        eng = wb / (K4_CALL_GBS * 1e9) * 1e3                        # ms per tile
        per_chunk = tiles_per_chunk * n_mat * eng * (1 + TILE_OVH)
        act = tiles_per_chunk * n_mat * K4_COLS * in_dim * ACT_BPW / (H2C_GBS * 1e9) * 1e3
        res = tiles_per_chunk * n_mat * shape_rows * K4_COLS * 4 / (C2H_GBS * 1e9) * 1e3
        card_chunk_ms += LAYERS * (per_chunk + act + res)
    card_tok = card_chunk_ms / 32
    cpu_tok = (1 - M1_SHARE) * FFN_MS_TOK
    wall = max(card_tok, cpu_tok) + JOIN_MS_TOK
    rows.append(("M1 share-0.12 wall ms/tok (chat)", round(wall, 2), M1_WALL_CHAT))
    for name, val, meas in rows:
        print(f"  {name:44s} model {val:8.3f}  measured {meas:8.3f}")
    print(f"  card slice at share 0.12: model {card_tok:.1f} ms/tok vs CPU {cpu_tok:.1f}"
          f" -> wall set by {'card' if card_tok > cpu_tok else 'CPU'}")
    print(f"  residual: measured wait {M1_WAIT_CHAT} ms/tok says the card finished "
          f"{M1_WAIT_CHAT:.2f} ms/tok late; model has it {cpu_tok - card_tok:.1f} ms/tok early "
          f"(per-tile overheads underestimated at this granularity; wall unaffected)")
    return wall


K4_COLS = 4  # tile K of the M1 engine


def m2_card_chunk_ms(share, n_dsp, eta, k_cols=64, passes=1, n_tail=None):
    """Card time per 64-token chunk for its resident slice; returns (total, parts).

    n_tail (fp32 tail units) caps the card rate: the AVX2 bit-exact tail costs
    20 D-mults + 160 lane FMAs + 7 reduce = 187 fp32 ops per (row, column),
    so the array can only consume 5120*2/187 = 54.8 x n_tail MACs/s.
    """
    dsp_ms = 0.0
    feed_ms = 0.0
    tail_ms = 0.0
    act_ms = 0.0
    res_ms = 0.0
    tail_cap = (n_tail is not None)
    for in_dim, out_dim, n_mat in ((IN_FFN, OUT_FFN, 2), (OUT_FFN, IN_FFN, 1)):
        rows = share * out_dim
        wb = rows * in_dim * 136 / 256 * n_mat * passes
        feed_ms += wb / (STREAM_GBS * 1e9) * 1e3
        macs = rows * in_dim * k_cols * n_mat
        if tail_cap:
            tail_ms += macs / (54.8 * n_tail * F_CLK) * 1e3
            dsp_ms += macs / (2 * n_dsp * eta * F_CLK) * 1e3
        else:
            dsp_ms += macs / (2 * n_dsp * eta * F_CLK) * 1e3
        act_ms += k_cols * in_dim * ACT_BPW * n_mat / (H2C_GBS * 1e9) * 1e3
        res_ms += rows * k_cols * 4 * n_mat / (C2H_GBS * 1e9) * 1e3
    core = max(dsp_ms, feed_ms, tail_ms) if tail_cap else max(dsp_ms, feed_ms)
    total = LAYERS * (core + act_ms + res_ms) + 0.33  # +3 jobs/chunk overhead
    bind = "feed"
    if tail_cap and tail_ms >= feed_ms and tail_ms >= dsp_ms: bind = "tail"
    elif not tail_cap or dsp_ms >= feed_ms: bind = "DSP"
    return total, {"dsp": LAYERS * core, "act": LAYERS * act_ms, "res": LAYERS * res_ms,
                   "ovh": 0.33, "bind": bind}


def m2_card_ms(share, n_dsp, eta, k_cols=64, passes=1):
    return m2_card_chunk_ms(share, n_dsp, eta, k_cols, passes)[0]


def m2_predict(share, n_dsp, eta, passes=1, k_cols=64, verbose=False, n_tail=None):
    total, parts = m2_card_chunk_ms(share, n_dsp, eta, k_cols, passes, n_tail)
    card_tok = total / k_cols
    cpu_tok = (1 - share) * FFN_MS_TOK
    wall = max(card_tok, cpu_tok) + JOIN_MS_TOK
    chat = 1000 / (TOTAL_MS_TOK - FFN_MS_TOK + wall)
    med = 1000 / (TOTAL_MS_TOK_MED - FFN_MS_TOK_MED + wall)
    if verbose:
        peak_tflops = 2 * n_dsp * F_CLK * 2 / 1e12
        deliv = (share * k_cols * FFN_FLOP_TOK / LAYERS / 1e12) / (parts["dsp"] / LAYERS * 1e-3)
        bind = parts["bind"]
        print(f"  share {share:.3f} N={n_dsp:4d} eta={eta:.2f} passes={passes}: "
              f"card {card_tok:5.2f} cpu {cpu_tok:5.2f} wall {wall:5.2f} ms/tok -> "
              f"chat {chat:5.2f} med {med:5.2f} tok/s "
              f"[{bind}-bound; peak {peak_tflops:.2f} TFLOP/s, array delivers ~{deliv:.2f}]")
    return chat, med, card_tok, cpu_tok


def main():
    print("\n== M2 prediction sweep (chat = 293 tok, med = 1768 tok prefill) ==")
    share_cap = RESIDENT_GB * 1e9 / FFN_WBYTES
    print(f"  residency cap: {RESIDENT_GB} GB / {FFN_WBYTES / 1e9:.2f} GB FFN = share {share_cap:.3f}")
    base_chat = 1000 / TOTAL_MS_TOK
    base_med = 1000 / TOTAL_MS_TOK_MED
    wall_m1 = validate()
    m1_chat = 1000 / (TOTAL_MS_TOK - FFN_MS_TOK + wall_m1)
    m1_med = 1000 / (TOTAL_MS_TOK_MED - FFN_MS_TOK_MED + wall_m1)
    print(f"  baselines: GPU-only chat {base_chat:.2f} med {base_med:.2f}; "
          f"M1 fpga12 model {m1_chat:.2f}/{m1_med:.2f} (measured 11.93/11.44)")
    for n_dsp in (512, 768, 1024, 1408):
        for eta in (0.6, 0.83, 1.0):
            for passes in (1, 2):
                m2_predict(share_cap, n_dsp, eta, passes, verbose=True)

    print("\n== minimum viable array (system CPU-bound while card < CPU slice) ==")
    s = share_cap
    for n_dsp in (512, 1024):
        lo, hi = 0.05, 1.0
        for _ in range(40):
            mid = (lo + hi) / 2
            card = m2_card_chunk_ms(s, n_dsp, mid)[0] / 64
            if card > (1 - s) * FFN_MS_TOK:
                lo = mid
            else:
                hi = mid
        print(f"  N={n_dsp}: system stays CPU-bound down to eta ~ {hi:.2f} "
              f"({2 * n_dsp * hi * F_CLK * 2 / 1e12:.2f} TFLOP/s peak)")

    print("\n== fp32 tail sizing (the AVX2 tail costs 187 fp32 ops per row-column; " +
          "the array consumes 54.8 x n_tail MAC/s) ==")
    for n_tail in (8, 16, 24, 32, 48, 75):
        n_dsp = max(1, round(13.7 * n_tail))   # array sized to match the tail
        card_ms = m2_card_chunk_ms(share_cap, n_dsp, 1.0, n_tail=n_tail)[0] / 64
        cpu = (1 - share_cap) * FFN_MS_TOK
        wall = max(card_ms, cpu) + JOIN_MS_TOK
        chat = 1000 / (TOTAL_MS_TOK - FFN_MS_TOK + wall)
        print(f"  n_tail={n_tail:2d}: card {card_ms:6.2f} cpu {cpu:5.2f} wall {wall:6.2f} ms/tok "
              f"-> chat {chat:5.2f} tok/s; array at {27.4 * n_tail:5.0f} MAC/cycle "
              f"({54.8 * n_tail * F_CLK / 1e9:.0f} GMAC/s = {108.0 * n_tail * F_CLK / 1e12:.2f} TFLOP/s)")

    print("\n== budgets (XCKU5P: 1824 DSP, 64 URAM, ~217k CLB LUT; M4 build 106,061 LUT, 118 DSP) ==")
    for n_dsp in (1024, 1408):
        tail_dsp = 60
        print(f"  array {n_dsp} + existing 118 + tail ~{tail_dsp} = {n_dsp + 118 + tail_dsp} DSP "
              f"({(n_dsp + 118 + tail_dsp) / 1824:.0%})")
    gate_tile = 64 * IN_FFN * ACT_BPW / 1024
    down_tile = 64 * OUT_FFN * ACT_BPW / 1024
    print(f"  activation tiles: gate/up {gate_tile:.0f} KiB, down {down_tile:.0f} KiB "
          f"(URAM 36 KiB each; double-buffered gate/up ~{2 * gate_tile / 36:.0f} URAM, "
          f"down K=64 ~{2 * down_tile / 36:.0f} URAM or K=32 sub-tiles)")
    act_port = 32 * 64  # B/cycle for 32 weights x 64 cols per cycle
    uram_port = 64 * 2 * 72 / 8
    print("  fp32 tail (corrected): per row-column 20 D-mults + 160 lane FMAs + 7 reduce = 187 ops;"
          " at 64 columns per row-pass the tail needs ~75 ops/cycle at the 160-cycle array rate -"
          " ~830 LUT + 2 DSP per unit means the tail, not the DSP array, sizes the fabric. "
          "The card rate is 54.8 x n_tail MAC/s (27.4 MAC per tail op).")
    print(f"  activation read port: {act_port} B/cycle needed at full array rate; "
          f"URAM dual-port total {uram_port:.0f} B/cycle -> "
          f"{'32-col sub-tiles (passes=2) or BRAM assist required' if uram_port < act_port else 'fits'}")


if __name__ == "__main__":
    main()
