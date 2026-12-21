# M2 study 5: the prefill-only bitstream question

Date: 2026-12-21. Owner question: report how much area dropping the decode path frees and how
long reprogramming takes, i.e. whether a prefill-only bitstream is worth building. Source: the
cycle model (`hw/model/m2_cycle_model.py`), study 1's area breakdown, and the box syslog.

## Verdict

No prefill-only bitstream. The K=64 core serves decode jobs at the full DDR4 stream rate, so the
old K-column engine can be deleted outright and decode keeps its measured +2.5-3%. A prefill-only
image would give up decode for zero area in return: the old engine's 50.36k LUT only frees up
*because* the new core replaces it, and keeping it beside the core would leave the core short.

## The claim, checked with numbers

The K=64 core streams weights from DDR4 at the M4 rate (29.59 B/cycle = 9.86 GB/s = 55.7 useful
IQ4_XS weights/cycle), so one 5,120-weight row takes 91.9 cycles regardless of how many activation
columns are valid. Compute is nowhere near binding at decode K:

| K | MAC path | fp32 tail path | tail demand of 75 units | row time |
|---|---|---|---|---|
| 2 | 5.0 cyc | 5.0 cyc | 4.07/cyc | 91.9 cyc (stream-bound) |
| 3 | 7.5 | 7.5 | 6.10 | 91.9 (stream-bound) |
| 4 | 10.0 | 10.0 | 8.14 | 91.9 (stream-bound) |
| 7 | 17.5 | 17.5 | 14.24 | 91.9 (stream-bound) |
| 64 | 160.0 | 159.6 | 74.80 | 160.0 (compute-bound) |

At K=4 the array uses 128 of 2,048 MAC lanes and 8.1 of ~75 tail units, and the row time equals the
pure stream time. The M4 engine measured 9.67 GB/s on K=4 calls; the new core streams 9.86 GB/s on
the same bytes, so the decode share and its measured wall-clock gain are preserved. Decode jobs are
just narrow prefill rows: ne11 = 2..7 valid columns, activations tiny against URAM, and the design
already needs partial-column support for the 37-column final chunk of a 293-token prompt. The tail
replays the per-column vec_dot order independent of K (study 2), so bit-exactness carries over.
(The numbers in study 1's closing paragraph were off - 256 of 2,048 MAC lanes and ~8 of 72 tail
ops per cycle at K=4; the correct figures are 128 lanes and 4.7 of 75 units - but the conclusion
they supported survives, which is why this note exists.)

## Area freed by dropping the decode path

Study 1: the K-column engine plus its four activation buffers = 50,360 LUT. That is the budget the
K=64 core inherits; the shared 7.4k (iq4xs_decode 5,591, realign 1,802, fifos) stays for both
phases. A prefill-only image frees nothing additional - it only deletes capability.

## Reprogramming cost (measured, box syslog 2026-12-19 00:32)

- JTAG program + MIG calibration: 00:32:23 -> 00:32:35 = **12 s**
- PCIe rescan + `insmod xdma` + 2 GB weight reload: + ~5 s (reload alone is 0.6 s at 3.4 GB/s)
- **End-to-end ~15-20 s.** Cheap enough that the phase-switch argument against prefill-only is
  weak on latency grounds; the argument is area and capability, settled above.
