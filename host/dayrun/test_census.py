#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Synthetic test for census.py. Run: python3 host/dayrun/test_census.py

The INFO lines are copied from a real -lv 3 server log (Qwen3.8-27B, hook build). That log has no
DEBUG lines, so the DEBUG lines below are built from the format strings in
tools/server/server-context.cpp (SLT_DBG prefix "slot %12.*s: id %2d | task %d | "), and the hook
summary from fwe_hook.cpp summary().
"""

import contextlib
import csv
import io
import os
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import census  # noqa: E402

TS = "0.04.%03d.000"


def dbg(i, task, msg):
    return "%s D slot %-12.12s: id  0 | task %d | %s" % (TS % i, msg[0], task, msg[1])


def build_log():
    L = [
        "0.00.071.040 I srv  llama_server: initializing ...",
        "0.03.081.895 I srv    load_model: initializing, n_slots = 1, n_ctx_slot = 32768, kv_unified = 'false'",
        "fwe_hook: enabled, share gate 0.0000 up 0.0000 down 0.0000, engine 7.60 GB/s for polling, verify 0",
        "0.04.036.515 I slot get_availabl: id  0 | task -1 | selected slot by LRU, n_tokens = 0, t_last = -1",
        "0.04.036.545 I slot launch_slot_: id  0 | task 0 | processing task, is_child = 0",
    ]
    i = [0]

    def tok(task, n):
        i[0] += 1
        L.append(dbg(i[0], task, ("process_token", "n_gen = %d, n_remaining = %d, next token:   220 ' x'" % (n, 512 - n))))

    def p1(task):
        i[0] += 1
        L.append(dbg(i[0], task, ("handle_last_sampled_token",
                                  "slot decode token, id=1234, n_ctx = 32768, n_tokens = 80, truncated = 0")))

    def pd(task, d):
        i[0] += 1
        L.append(dbg(i[0], task, ("handle_last_sampled_token",
                                  "generate_draft: id=1234, #tokens=80, #draft=%d, pos_next=80" % d)))

    def acc(task, a, d):
        L.append(dbg(i[0], task, ("update_slots", "accepted %d/%d draft tokens, new n_tokens = 90" % (a, d))))

    # task 0: prefill emits token 1
    n = 0
    n += 1; tok(0, n)
    p1(0); n += 1; tok(0, n)                                           # K=1, 1 token
    pd(0, 2); n += 1; tok(0, n); n += 1; tok(0, n); n += 1; tok(0, n); acc(0, 2, 2)   # K=3, 3 tokens
    pd(0, 2); n += 1; tok(0, n); acc(0, 0, 2)                          # K=3, 1 token
    p1(0)
    i[0] += 1  # a token whose text is a newline: the line breaks in two
    L.append(dbg(i[0], 0, ("process_token", "n_gen = %d, n_remaining = 400, next token:   198 '" % (n + 1))))
    L.append("'")
    n += 1
    pd(0, 2)                                                           # K=3, rejected, restored: 0 tokens
    L.append(dbg(i[0], 0, ("update_slots", "restoring speculative checkpoint (pos_min = 1, pos_max = 2, size = 3)")))
    pd(0, 1); n += 1; tok(0, n); n += 1; tok(0, n); acc(0, 1, 1)       # K=2 replay, 2 tokens
    pd(0, 8)                                                           # K=9 n-gram draft, 6 tokens
    for _ in range(6):
        n += 1; tok(0, n)
    assert n == 15
    L += [
        "1.06.319.360 I slot print_timing: id  0 | task 0 | prompt eval time =    1740.31 ms /    72 tokens (   24.17 ms per token,    41.37 tokens per second)",
        "1.06.319.362 I slot print_timing: id  0 | task 0 |        eval time =   60542.45 ms /    15 tokens (  118.48 ms per token,     8.44 tokens per second)",
        "1.06.319.376 I slot print_timing: id  0 | task 0 | draft acceptance = 0.73059 (    8 accepted /    15 generated), mean len =  2.71",
        "1.06.319.436 I slot      release: id  0 | task 0 | stop processing: n_tokens = 583, truncated = 0",
        "1.06.332.642 I slot get_availabl: id  0 | task -1 | selected slot by LRU, n_tokens = 583, t_last = 97047782773",
        "1.06.437.648 I slot launch_slot_: id  0 | task 194 | processing task, is_child = 0",
        "1.13.602.806 I slot print_timing: id  0 | task 194 | prompt processing, n_tokens =   1288, progress = 0.71, t =   6.86 s / 187.89 tokens per second",
    ]
    # task 194: prefill token, K=1 x2, K=5 with 5 tokens
    n = 0
    n += 1; tok(194, n)
    p1(194); n += 1; tok(194, n)
    p1(194); n += 1; tok(194, n)
    pd(194, 4)
    for _ in range(5):
        n += 1; tok(194, n)
    acc(194, 4, 4)
    assert n == 8
    L += [
        "fwe_hook summary: 6 weights, 0.0 MiB of DDR4 used, upload 0.0 MiB in 0.00 s, decode calls per weight (= tokens) 4",
        "  graphs 40, fingerprint checks 40, graph_begin 3.1 us per graph, in-place reloads 0",
        "  role       n   calls  share   acts |     pre     h2c  engine    done    post    rows |     cpu    wait  polls in_loop",
        "  ffn_gate   2       8 0.0000      0 |     0.0     0.0     0.0     0.0     0.0     0.0 |   900.0     0.0   0.00    0.0%",
        "  ffn_up     2       8 0.0000      0 |     0.0     0.0     0.0     0.0     0.0     0.0 |   900.0     0.0   0.00    0.0%",
        "  ffn_down   2       8 0.0000      0 |     0.0     0.0     0.0     0.0     0.0     0.0 |   900.0     0.0   0.00    0.0%",
    ]
    return "\n".join(L) + "\n"


def build_trace(n_passes):
    hdr = "slice,name,rows_fpga,rows_total,load_act,in_loop,pre_ns,h2c_ns,engine_ns,done_ns,post_ns,rows_ns,cpu_ns,wait_ns,polls"
    out = [hdr]
    cpu = {"ffn_gate": 1000, "ffn_up": 2000, "ffn_down": 3000}
    for p in range(n_passes):
        s = 0
        for layer in (3, 6):
            for role in ("ffn_gate", "ffn_up", "ffn_down"):
                rows = 5120 if role == "ffn_down" else 17408
                out.append("%d,blk.%d.%s.weight,0,%d,0,0,100,0,0,0,0,0,%d,0,0" % (s, layer, role, rows, cpu[role] + p))
                s += 1
    return "\n".join(out) + "\n"


RESULTS = ("t1a,A_new,15,8.561,59691,15,8,72,1760,61.5,3b3ed8c490d6\n"
           "t1a,B_doc,8,8.0,1000,4,4,1804,9430,12.0,0123456789ab\n")


def run(args):
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        rc = census.main(args)
    return rc, buf.getvalue()


def main():
    fails = 0

    def check(cond, what):
        nonlocal fails
        print(("ok    " if cond else "FAIL  ") + what)
        fails += 0 if cond else 1

    with tempfile.TemporaryDirectory() as d:
        log, trace, res, out = (os.path.join(d, x) for x in ("s.log", "t.csv", "r.csv", "c.csv"))
        open(log, "w").write(build_log())
        open(trace, "w").write(build_trace(4))
        open(res, "w").write(RESULTS)

        rc, text = run(["--log", log, "--trace", trace, "--results", res, "--csv", out, "--expect-layers", "2"])
        print(text)
        rows = {r["tag"] + r["name"]: r for r in csv.DictReader(open(out))}
        a, b, al = rows["t1aA_new"], rows["t1aB_doc"], rows["ALL"]
        check(rc == 0, "exit 0 with a passing --expect-layers 2")
        check(a["gen_tokens"] == "15" and b["gen_tokens"] == "8" and al["gen_tokens"] == "23", "generated tokens")
        check(a["decode_passes"] == "7" and b["decode_passes"] == "3" and al["decode_passes"] == "10", "decode passes")
        check((al["k1_passes"], al["k1_tokens"]) == ("4", "4"), "K=1 passes/tokens")
        check((al["k2_passes"], al["k2_tokens"]) == ("1", "2"), "K=2 passes/tokens (replay)")
        check((al["k3_passes"], al["k3_tokens"]) == ("3", "4"), "K=3 passes/tokens (incl. restored pass)")
        check((al["k4-7_passes"], al["k4-7_tokens"]) == ("1", "5"), "K=4-7 passes/tokens")
        check((al["k8+_passes"], al["k8+_tokens"]) == ("1", "6"), "K=8+ passes/tokens")
        check(al["restored_passes"] == "1" and al["prefill_tokens_out"] == "2", "restored (replayed) pass, prompt-pass tokens")
        check(a["sc_calls"] == "12" and b["sc_calls"] == "12" and al["sc_calls"] == "24", "sc calls split per prompt")
        check(al["sc_pass_frac"] == "0.4" and al["sc_token_frac"] == str(round(4 / 23, 4)), "sc fractions")
        check(al["sc_calls_per_gen_token"] == str(round(24 / 23, 4)), "sc calls per generated token")
        roles = {r["role"]: r for r in csv.DictReader(open(os.path.splitext(out)[0] + ".roles.csv"))}
        check(roles["ffn_gate"]["cpu_us_median"] == "1.0" and roles["ffn_down"]["cpu_us_p90"] == "3.0"
              and roles["ffn_up"]["registered"] == "2", "per-role cpu median/p90 and registered count")

        rc, text = run(["--log", log, "--trace", trace, "--results", res, "--expect-layers", "3"])
        check(rc == 1 and "CHECK FAIL" in text, "--expect-layers 3 fails")

        rc, text = run(["--log", log, "--trace", os.path.join(d, "absent.csv"), "--results", res, "--csv", out])
        al = [r for r in csv.DictReader(open(out)) if r["tag"] == "ALL"][0]
        check(rc == 0 and "missing" in text and al["sc_calls"] == "" and al["decode_passes"] == "10",
              "missing trace: log metrics still reported")
        open(trace, "w").write(build_trace(0))
        rc, text = run(["--log", log, "--trace", trace, "--results", res])
        check(rc == 0 and "header only" in text, "header-only trace handled")

        # stale roles CSV: a run with no trace rows must not leave the previous run's roles file behind
        rp = os.path.splitext(out)[0] + ".roles.csv"
        open(trace, "w").write(build_trace(4))
        run(["--log", log, "--trace", trace, "--results", res, "--csv", out])
        had_rows = len(list(csv.DictReader(open(rp)))) == 3
        open(trace, "w").write(build_trace(0))
        rc, text = run(["--log", log, "--trace", trace, "--results", res, "--csv", out])
        lines = open(rp).read().splitlines()
        check(had_rows and rc == 0 and lines == [",".join(census.ROLE_COLS)],
              "header-only trace rewrites roles CSV to header only (no stale rows)")
        os.remove(rp)
        run(["--log", log, "--trace", os.path.join(d, "absent.csv"), "--results", res, "--csv", out])
        check(os.path.exists(rp) and open(rp).read().splitlines() == [",".join(census.ROLE_COLS)],
              "missing trace writes a header-only roles CSV")

        # summary line with no role rows (registered weights, zero single-column calls)
        norole = os.path.join(d, "norole.log")
        open(norole, "w").write("\n".join(l for l in build_log().splitlines()
                                          if not l.startswith("  ffn_")) + "\n")
        rc, text = run(["--log", norole, "--trace", trace, "--results", res, "--expect-tensors", "6"])
        check(rc == 0 and "nothing to compare" not in text
              and "CHECK ok  : --expect-tensors 6 = 6 vs registered tensors (hook summary) = 6" in text,
              "hook summary without role rows: weight count used as registered count")
        rc, text = run(["--log", norole, "--trace", trace, "--results", res, "--expect-tensors", "7"])
        check(rc == 1 and "CHECK FAIL" in text, "hook summary without role rows: wrong --expect-tensors fails")

        # nearest-rank percentile
        check(census.pct(range(1, 11), 90) == 9, "p90 of 1..10 is 9")
        check(census.pct(range(1, 31), 90) == 27, "p90 of 1..30 is 27")
        check(census.pct([5], 90) == 5 and census.pct([], 90) is None, "p90 of one sample / no samples")

        lv3 = os.path.join(d, "lv3.log")
        open(lv3, "w").write("\n".join(l for l in build_log().splitlines() if " D slot " not in l) + "\n")
        rc, text = run(["--log", lv3, "--results", res])
        check(rc == 0 and "-lv 5" in text, "-lv 3 log: tells the user to rerun with -lv 5")

        # single-slot requirement
        rc, text = run(["--log", log, "--trace", trace, "--results", res])
        check(rc == 0 and "NOT a batch census" not in text and "n_slots" not in text,
              "single-slot log (n_slots = 1, no overlap): passes, no note")
        two = os.path.join(d, "two.log")
        open(two, "w").write(build_log().replace("n_slots = 1,", "n_slots = 2,"))
        rc, text = run(["--log", two, "--trace", trace, "--results", res])
        check(rc == 1 and "n_slots = 2" in text and "NOT a batch census" in text and "--allow-multi-slot" in text,
              "n_slots = 2 log is refused with a note")
        rc, text = run(["--log", two, "--trace", trace, "--results", res, "--allow-multi-slot"])
        check(rc == 0 and "NOT a batch census" in text, "n_slots = 2 with --allow-multi-slot: note, exit 0")
        old = os.path.join(d, "srv_init.log")  # the other INFO form of the slot count
        open(old, "w").write(build_log().replace(
            "load_model: initializing, n_slots = 1, n_ctx_slot = 32768, kv_unified = 'false'",
            "init: initializing slots, n_slots = 3"))
        rc, text = run(["--log", old, "--trace", trace, "--results", res])
        check(rc == 1 and "n_slots = 3" in text, "'init: initializing slots, n_slots = N' form parsed")
        noslot = os.path.join(d, "noslot.log")
        open(noslot, "w").write("\n".join(l for l in build_log().splitlines() if "n_slots" not in l) + "\n")
        rc, text = run(["--log", noslot, "--trace", trace, "--results", res])
        check(rc == 0 and "no 'n_slots = N' line" in text, "log without n_slots: note only, exit 0")
        # overlap: task 194 launched before task 0 printed eval time / release
        lines = build_log().splitlines()
        launch = [l for l in lines if "task 194 | processing task" in l][0]
        lines.remove(launch)
        lines.insert(next(i for i, l in enumerate(lines) if "task 0 | processing task" in l) + 1, launch)
        ov = os.path.join(d, "overlap.log")
        open(ov, "w").write("\n".join(lines) + "\n")
        rc, text = run(["--log", ov, "--trace", trace, "--results", res])
        check(rc == 1 and "task 194 launched before task 0 finished" in text and "NOT a batch census" in text,
              "overlapping tasks are flagged and refused")
        rc, text = run(["--log", ov, "--trace", trace, "--results", res, "--allow-multi-slot"])
        check(rc == 0 and "task 194 launched before task 0 finished" in text,
              "overlapping tasks with --allow-multi-slot: note, exit 0")

    print("\n%s" % ("ALL PASSED" if not fails else "%d FAILED" % fails))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
