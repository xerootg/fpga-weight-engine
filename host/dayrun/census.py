#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""How often does the M1 single-column FPGA hook fire in production?

Reads three outputs of one llama-server run with the FWE hook built in and FWE_SHARE=0:

  --trace    FWE_TRACE CSV from host/llama-hook/fwe_hook.cpp: one row per single-column IQ4_XS
             ffn_gate/up/down matmul call, in time order (no timestamps). Optional: a missing or
             header-only trace (server aborted before the exit flush) is reported, not fatal.
  --log      llama-server stderr+stdout log. Per-pass data needs DEBUG verbosity: run the server
             with `-lv 5`. At `-lv 3` (INFO) the server prints no per-pass line at all, only the
             per-task summaries; the tool then reports what it can and says so.
  --results  lab client results.csv: tag,name,predicted_n,predicted_per_second,predicted_ms,
             draft_n,draft_n_accepted,prompt_n,prompt_ms,wall_s,md5 (header line optional).

Usage:
  python3 host/dayrun/census.py --log t1a.server.log --trace t1a.trace.csv \
      --results t1a.results.csv --csv t1a.census.csv [--expect-layers N] [--expect-tensors N]

Writes a text table to stdout, the per-prompt table (plus an ALL row) to --csv and the per-role
CPU time table to <csv stem>.roles.csv. Exit status 1 if an --expect-* check fails, or if the run is
not a single-slot run (below) and --allow-multi-slot is not given.

Single slot only. The per-pass DEBUG lines describe one slot's work, not the shared matmul batch the
server builds from all slots: with several slots generating at once, two K = 1 slot passes can share
one K = 2 batch where the M1 hook cannot fire. So the K histogram is a batch census only for a
single-slot server (production runs `-np 1`). The tool reads the slot count from the INFO line
"... n_slots = N ..." and also flags overlapping tasks (a task launched before the previous one's
"eval time" or "stop processing" line). Either one prints a NOTE and exits 1 unless
--allow-multi-slot is given; a log without the n_slots line gets a NOTE only.

How passes are counted (tools/server/server-context.cpp, all at LOG_DBG = verbosity 5):
  "slot handle_last_: id  0 | task T | slot decode token, id=..."  -> one decode pass, K = 1
  "slot handle_last_: id  0 | task T | generate_draft: ... #draft=D, ..." -> one decode pass, K = 1 + D
  "slot process_toke: id  0 | task T | n_gen = N, n_remaining = R, next token: ..." -> one generated
      token, credited to the last pass started for task T (tokens before the first pass of a task
      come from the prompt pass: the first token is sampled from the prefill logits).
  "restoring speculative checkpoint" -> the open pass is a verification whose result is replayed
      (it emits no token itself; the replay is the next pass).
Prompt (prefill) batches never go through handle_last_sampled_token, so they are not decode passes.
Task boundaries: "launch_slot_: ... | task T | processing task, is_child = 0" (INFO). Tasks are
matched to results.csv rows in launch order.

The trace has no timestamps, so it is cut into sweeps: a sweep ends when a tensor name repeats or
the layer index goes back. A K = 1 pass through the CPU layers is one full sweep (every registered
tensor once). Full sweeps are handed to prompts in order, by each prompt's K = 1 pass count from the
log; this is exact when the totals agree and is flagged otherwise.

Expected calls per K = 1 pass = number of tensors the hook registered. The hook prints them at exit
(FWE_QUIET=0) in its summary table: "  ffn_gate  N  calls share acts | ...". --expect-layers N checks
3 x N (all three roles IQ4_XS in N CPU layers); --expect-tensors N checks N directly, which is the
right check for mixed-quant (UD) models where not every role of a layer is IQ4_XS.
"""

import argparse
import csv
import math
import os
import re
import statistics
import sys

ROLES = ("ffn_gate", "ffn_up", "ffn_down")
BUCKETS = ("1", "2", "3", "4-7", "8+")

# --- log patterns -----------------------------------------------------------------------------------
RE_LAUNCH = re.compile(r"launch_slot_: id +(\d+) \| task (\d+) \| processing task, is_child = (\d+)")
RE_PASS1 = re.compile(r"\| task (\d+) \| slot decode token, id=")
RE_PASSD = re.compile(r"\| task (\d+) \| generate_draft: id=-?\d+, #tokens=\d+, #draft=(\d+)")
RE_TOKEN = re.compile(r"\| task (\d+) \| n_gen = (\d+), n_remaining = -?\d+, next token:")
RE_RESTORE = re.compile(r"\| task (\d+) \| restoring speculative checkpoint")
RE_ACCEPT = re.compile(r"\| task (\d+) \| accepted +(\d+)/ *(\d+) draft tokens")
RE_PROMPT = re.compile(r"\| task (\d+) \| prompt eval time = +[\d.]+ ms / +(\d+) tokens")
RE_EVAL = re.compile(r"\| task (\d+) \| +eval time = +[\d.]+ ms / +(\d+) tokens")
RE_DRAFT_ACC = re.compile(r"\| task (\d+) \| draft acceptance = [\d.]+ \( *(\d+) accepted / *(\d+) generated\)")
RE_HOOK_SUMMARY = re.compile(r"fwe_hook summary: (\d+) weights")
RE_HOOK_ROLE = re.compile(r"(?:^|\s)(ffn_gate|ffn_up|ffn_down)\s+(\d+)\s+(\d+)\s+[\d.]+\s+\d+\s+\|")
RE_LAYER = re.compile(r"blk\.(\d+)\.")
RE_NSLOTS = re.compile(r"\bn_slots = (\d+)")
RE_RELEASE = re.compile(r"\| task (\d+) \| stop processing:")


def bucket(k):
    if k <= 3:
        return str(k)
    return "4-7" if k <= 7 else "8+"


class Task:
    def __init__(self, tid):
        self.tid = tid
        self.passes = []  # [K, tokens, restored]
        self.prefill_tokens_out = 0
        self.last_n_gen = 0
        self.prompt_n = None
        self.eval_n = None
        self.draft_acc = None


def parse_log(path):
    tasks, order = {}, []
    hook = {"weights": None, "roles": {}}
    # n_slots: first "n_slots = N" in the log (None if absent). overlaps: (open task, launched task)
    # pairs where a task was launched while another had not yet printed its eval time / release line.
    slots = {"n_slots": None, "overlaps": []}
    open_tasks = set()
    dbg_lines = 0
    with open(path, errors="replace") as f:
        for line in f:
            m = RE_LAUNCH.search(line)
            if m:
                if m.group(3) == "0":
                    tid = int(m.group(2))
                    slots["overlaps"] += [(o, tid) for o in sorted(open_tasks)]
                    open_tasks.add(tid)
                    tasks[tid] = Task(tid)
                    order.append(tid)
                continue
            if slots["n_slots"] is None:
                m = RE_NSLOTS.search(line)
                if m:
                    slots["n_slots"] = int(m.group(1))
                    continue
            m = RE_PASS1.search(line) or RE_PASSD.search(line)
            if m:
                dbg_lines += 1
                t = tasks.get(int(m.group(1)))
                if t is not None:
                    k = 1 if m.re is RE_PASS1 else 1 + int(m.group(2))
                    t.passes.append([k, 0, False])
                continue
            m = RE_TOKEN.search(line)
            if m:
                dbg_lines += 1
                t = tasks.get(int(m.group(1)))
                if t is not None:
                    if t.passes:
                        t.passes[-1][1] += 1
                    else:
                        t.prefill_tokens_out += 1
                    t.last_n_gen = max(t.last_n_gen, int(m.group(2)))
                continue
            m = RE_RESTORE.search(line)
            if m:
                t = tasks.get(int(m.group(1)))
                if t is not None and t.passes:
                    t.passes[-1][2] = True
                continue
            for rx, attr in ((RE_PROMPT, "prompt_n"), (RE_EVAL, "eval_n")):
                m = rx.search(line)
                if m and int(m.group(1)) in tasks:
                    setattr(tasks[int(m.group(1))], attr, int(m.group(2)))
                    if rx is RE_EVAL:
                        open_tasks.discard(int(m.group(1)))
            m = RE_RELEASE.search(line)
            if m:
                open_tasks.discard(int(m.group(1)))
                continue
            m = RE_DRAFT_ACC.search(line)
            if m and int(m.group(1)) in tasks:
                tasks[int(m.group(1))].draft_acc = (int(m.group(2)), int(m.group(3)))
            m = RE_HOOK_SUMMARY.search(line)
            if m:
                hook["weights"] = int(m.group(1))
                hook["roles"] = {}
                continue
            m = RE_HOOK_ROLE.search(line)
            if m and hook["weights"] is not None:
                hook["roles"][m.group(1)] = (int(m.group(2)), int(m.group(3)))
    return [tasks[t] for t in order], hook, dbg_lines, slots


def parse_results(path):
    rows = []
    with open(path, newline="") as f:
        for r in csv.reader(f):
            if not r or r[0].strip() == "tag" or r[0].startswith("#"):
                continue
            def num(i, cast=int):
                try:
                    return cast(r[i])
                except (IndexError, ValueError):
                    return None
            rows.append({"tag": r[0], "name": r[1] if len(r) > 1 else "", "predicted_n": num(2),
                         "draft_n": num(5), "draft_n_accepted": num(6), "prompt_n": num(7)})
    return rows


def parse_trace(path):
    """Returns (rows, status). rows: list of (name, role, layer, cpu_ns)."""
    if not path:
        return None, "not given"
    if not os.path.exists(path):
        return None, "missing (server aborted before the exit flush?)"
    rows = []
    with open(path, newline="") as f:
        rd = csv.DictReader(f)
        if rd.fieldnames is None or "name" not in rd.fieldnames:
            return None, "empty or no header"
        for r in rd:
            try:
                name = r["name"]
                cpu = int(r["cpu_ns"])
            except (KeyError, TypeError, ValueError):
                continue  # a torn last line
            role = next((x for x in ROLES if ("." + x + ".") in name or name.endswith(x)), "other")
            m = RE_LAYER.search(name)
            rows.append((name, role, int(m.group(1)) if m else -1, cpu))
    if not rows:
        return None, "header only (no single-column call recorded)"
    return rows, "ok, %d calls" % len(rows)


def sweeps(rows):
    out, cur, seen, last_layer = [], [], set(), -1
    for i, (name, _role, layer, _cpu) in enumerate(rows):
        if cur and (name in seen or layer < last_layer):
            out.append(cur)
            cur, seen = [], set()
        cur.append(i)
        seen.add(name)
        last_layer = layer
    if cur:
        out.append(cur)
    return out


def pct(vals, p):
    s = sorted(vals)
    if not s:
        return None
    # nearest-rank: the ceil(p/100 * n)-th smallest sample (1-based)
    idx = min(len(s) - 1, max(0, math.ceil(p / 100.0 * len(s)) - 1))
    return s[idx]


def fmt(v, nd=3):
    if v is None:
        return "-"
    if isinstance(v, float):
        return ("%." + str(nd) + "f") % v
    return str(v)


def summarize(name_tag, name, passes, prefill_out, gen, sc_calls, extra):
    d = {"tag": name_tag, "name": name, "gen_tokens": gen, "prefill_tokens_out": prefill_out}
    d.update(extra)
    d["decode_passes"] = len(passes) if passes is not None else None
    for b in BUCKETS:
        d["k" + b + "_passes"] = None if passes is None else sum(1 for p in passes if bucket(p[0]) == b)
        d["k" + b + "_tokens"] = None if passes is None else sum(p[1] for p in passes if bucket(p[0]) == b)
    d["restored_passes"] = None if passes is None else sum(1 for p in passes if p[2])
    d["sc_calls"] = sc_calls
    d["sc_calls_per_gen_token"] = sc_calls / gen if (sc_calls is not None and gen) else None
    if passes:
        d["sc_pass_frac"] = d["k1_passes"] / len(passes)
        d["sc_token_frac"] = d["k1_tokens"] / gen if gen else None
        d["mean_k"] = sum(p[0] for p in passes) / len(passes)
    else:
        d["sc_pass_frac"] = d["sc_token_frac"] = d["mean_k"] = None
    return d


COLS = ["tag", "name", "gen_tokens", "results_predicted_n", "prompt_n", "decode_passes", "mean_k",
        "k1_passes", "k1_tokens", "k2_passes", "k2_tokens", "k3_passes", "k3_tokens",
        "k4-7_passes", "k4-7_tokens", "k8+_passes", "k8+_tokens", "restored_passes", "prefill_tokens_out",
        "sc_calls", "sc_calls_per_gen_token", "sc_pass_frac", "sc_token_frac", "draft_n", "draft_n_accepted"]

ROLE_COLS = ["role", "tensors", "registered", "calls", "cpu_us_median", "cpu_us_p90", "cpu_us_mean"]


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--log", required=True)
    ap.add_argument("--trace")
    ap.add_argument("--results")
    ap.add_argument("--csv", help="per-prompt CSV output (roles go to <stem>.roles.csv)")
    ap.add_argument("--expect-layers", type=int, help="CPU FFN layers with all three roles IQ4_XS")
    ap.add_argument("--expect-tensors", type=int, help="IQ4_XS CPU FFN tensors the hook should register")
    ap.add_argument("--allow-multi-slot", action="store_true",
                    help="report a multi-slot or overlapping-task run (K is then per slot, not per batch) "
                         "without failing")
    a = ap.parse_args(argv)

    tasks, hook, dbg_lines, slots = parse_log(a.log)
    results = parse_results(a.results) if a.results else []
    trace, trace_status = parse_trace(a.trace)
    have_passes = dbg_lines > 0
    notes = []
    if not have_passes:
        notes.append("log has no per-pass DEBUG lines: restart the server with -lv 5 to get passes and K")

    # --- trace sweeps -------------------------------------------------------------------------------
    sw = sweeps(trace) if trace else []
    names = sorted({r[0] for r in trace}) if trace else []
    # The summary line's weight count is g.slices.size(), every registered tensor. The role rows skip
    # roles with zero calls, so their sum undercounts (or is absent) when some or all roles never fired.
    if hook["weights"] is not None:
        reg_hook = hook["weights"]
    elif hook["roles"]:
        reg_hook = sum(n for n, _c in hook["roles"].values())
    else:
        reg_hook = None
    n_reg = reg_hook if reg_hook is not None else (len(names) or None)
    full = [s for s in sw if n_reg and len(s) == n_reg]
    partial = [s for s in sw if not (n_reg and len(s) == n_reg)]

    # --- per prompt ---------------------------------------------------------------------------------
    n = max(len(tasks), len(results))
    if tasks and results and len(tasks) != len(results):
        notes.append("log has %d tasks, results.csv %d rows: matched in order" % (len(tasks), len(results)))
    k1_log_total = sum(1 for t in tasks for p in t.passes if p[0] == 1)
    exact_split = bool(trace) and have_passes and k1_log_total == len(full) and not partial
    if trace and have_passes and not exact_split:
        notes.append("trace has %d full + %d partial sweeps vs %d K=1 passes in the log: per-prompt "
                     "sc_calls are approximate (ALL row is exact)" % (len(full), len(partial), k1_log_total))
    rows, sweep_i = [], 0
    for i in range(n):
        t = tasks[i] if i < len(tasks) else None
        r = results[i] if i < len(results) else {}
        gen = (t.last_n_gen or t.eval_n) if t else None
        if gen is None:
            gen = r.get("predicted_n")
        sc = None
        if trace and t is not None and have_passes:
            k1 = sum(1 for p in t.passes if p[0] == 1)
            take = full[sweep_i:sweep_i + k1]
            sweep_i += k1
            sc = sum(len(s) for s in take)
        passes = t.passes if (t is not None and have_passes) else None
        rows.append(summarize(r.get("tag", ""), r.get("name", "task %d" % t.tid if t else ""), passes,
                              t.prefill_tokens_out if (t and have_passes) else None, gen, sc,
                              {"results_predicted_n": r.get("predicted_n"),
                               "prompt_n": (t.prompt_n if t and t.prompt_n is not None else r.get("prompt_n")),
                               "draft_n": r.get("draft_n") if r else (t.draft_acc[1] if t and t.draft_acc else None),
                               "draft_n_accepted": r.get("draft_n_accepted") if r else
                               (t.draft_acc[0] if t and t.draft_acc else None)}))
        if t and r.get("predicted_n") is not None and gen is not None and gen != r["predicted_n"]:
            notes.append("%s: log n_gen %d != results predicted_n %d" % (r.get("name"), gen, r["predicted_n"]))

    all_passes = [p for t in tasks for p in t.passes] if have_passes else None
    gen_all = sum(x["gen_tokens"] or 0 for x in rows)

    def ssum(key):
        vals = [x[key] for x in rows if x[key] is not None]
        return sum(vals) if vals else None

    overall = summarize("ALL", "", all_passes, ssum("prefill_tokens_out"), gen_all, len(trace) if trace else None,
                        {"results_predicted_n": ssum("results_predicted_n"), "prompt_n": ssum("prompt_n"),
                         "draft_n": ssum("draft_n"), "draft_n_accepted": ssum("draft_n_accepted")})
    rows.append(overall)

    # --- per role CPU time --------------------------------------------------------------------------
    role_rows = []
    if trace:
        for role in ROLES + ("other",):
            v = [r[3] for r in trace if r[1] == role]
            if not v:
                continue
            role_rows.append({"role": role, "tensors": len({r[0] for r in trace if r[1] == role}),
                              "registered": hook["roles"].get(role, (None,))[0], "calls": len(v),
                              "cpu_us_median": statistics.median(v) / 1e3, "cpu_us_p90": pct(v, 90) / 1e3,
                              "cpu_us_mean": sum(v) / len(v) / 1e3})

    # --- checks -------------------------------------------------------------------------------------
    checks, failed = [], False
    per_pass = None
    if trace and have_passes and k1_log_total:
        per_pass = len(trace) / k1_log_total
    elif full:
        per_pass = statistics.median(len(s) for s in full)
    if reg_hook is not None and names and reg_hook != len(names):
        checks.append(("hook registered tensors %d vs distinct names in trace %d" % (reg_hook, len(names)), False))
    for label, want in (("--expect-layers %s x 3" % a.expect_layers, 3 * a.expect_layers if a.expect_layers else None),
                        ("--expect-tensors %s" % a.expect_tensors, a.expect_tensors)):
        if want is None:
            continue
        got = []
        if per_pass is not None:
            got.append(("single-column calls per K=1 pass", per_pass))
        if n_reg is not None:
            got.append(("registered tensors (%s)" % ("hook summary" if reg_hook is not None else "trace names"), n_reg))
        if not got:
            checks.append(("%s = %d: nothing to compare (no trace, no hook summary)" % (label, want), False))
        for what, g in got:
            ok = abs(g - want) < 1e-9
            checks.append(("%s = %d vs %s = %s" % (label, want, what, fmt(g, 2)), ok))
    if a.expect_layers and n_reg and n_reg != 3 * a.expect_layers and n_reg % 3:
        notes.append("registered tensor count %d is not a multiple of 3: some layers have only some roles "
                     "in IQ4_XS, use --expect-tensors" % n_reg)
    failed = any(not ok for _m, ok in checks)

    # --- single-slot requirement --------------------------------------------------------------------
    why = []
    if slots["n_slots"] is not None and slots["n_slots"] != 1:
        why.append("the server ran with n_slots = %d" % slots["n_slots"])
    if slots["overlaps"]:
        why.append("tasks overlap (%s)" % ", ".join("task %d launched before task %d finished" % (b, o)
                                                   for o, b in slots["overlaps"][:4]))
    multi_slot = bool(why)
    if multi_slot:
        notes.insert(0, "%s: the K histogram counts per-slot passes, not shared matmul batches, so it is NOT "
                        "a batch census (two K=1 slot passes can share one K=2 batch where M1 cannot fire); "
                        "rerun with -np 1 and one request at a time%s" % (
                            "; ".join(why), "" if a.allow_multi_slot else " (or pass --allow-multi-slot)"))
    elif slots["n_slots"] is None:
        notes.append("no 'n_slots = N' line in the log: assumed a single-slot server (-np 1); the K histogram "
                     "is a batch census only if that is true")

    # --- text output --------------------------------------------------------------------------------
    print("census: log %s (%d tasks, %s), trace %s" % (a.log, len(tasks),
          "per-pass DEBUG lines found" if have_passes else "NO per-pass lines", trace_status))
    if hook["weights"] is not None:
        print("hook summary: %d weights; %s" % (hook["weights"], ", ".join(
            "%s %d tensors %d calls" % (k, v[0], v[1]) for k, v in hook["roles"].items())))
    else:
        print("hook summary: not in log (server did not exit cleanly, or FWE_QUIET=1)")
    if trace:
        print("trace sweeps: %d full (%s calls each), %d partial%s" % (
            len(full), n_reg, len(partial),
            (" (sizes %s)" % sorted({len(s) for s in partial})[:8]) if partial else ""))
    print()
    hdr = ["prompt", "gen", "passes", "meanK", "K=1 p/t", "K=2 p/t", "K=3 p/t", "K4-7 p/t", "K8+ p/t",
           "sc calls", "sc/tok", "sc pass%", "sc tok%"]
    table = [hdr]
    for x in rows:
        def pt(b):
            return "-" if x["k" + b + "_passes"] is None else "%d/%d" % (x["k" + b + "_passes"], x["k" + b + "_tokens"])
        table.append([(x["tag"] + " " + x["name"]).strip(), fmt(x["gen_tokens"]), fmt(x["decode_passes"]),
                      fmt(x["mean_k"], 2), pt("1"), pt("2"), pt("3"), pt("4-7"), pt("8+"), fmt(x["sc_calls"]),
                      fmt(x["sc_calls_per_gen_token"], 1),
                      "-" if x["sc_pass_frac"] is None else "%.1f" % (100 * x["sc_pass_frac"]),
                      "-" if x["sc_token_frac"] is None else "%.1f" % (100 * x["sc_token_frac"])])
    w = [max(len(r[i]) for r in table) for i in range(len(hdr))]
    for j, r in enumerate(table):
        print("  ".join(c.ljust(w[i]) if i == 0 else c.rjust(w[i]) for i, c in enumerate(r)))
        if j == 0 or j == len(table) - 2:
            print("  ".join("-" * x for x in w))
    print("(p/t = passes/tokens they emitted; sc = single-column, where the M1 hook can fire; "
          "the first token of each prompt comes from the prompt pass: %s)" % fmt(overall["prefill_tokens_out"]))
    if role_rows:
        print()
        print("per-call CPU time (cpu_ns, FWE_SHARE=0):")
        print("  %-8s %7s %10s %8s %10s %10s %10s" % ("role", "tensors", "registered", "calls", "median_us",
                                                    "p90_us", "mean_us"))
        for rr in role_rows:
            print("  %-8s %7d %10s %8d %10.1f %10.1f %10.1f" % (rr["role"], rr["tensors"], fmt(rr["registered"]),
                                                              rr["calls"], rr["cpu_us_median"], rr["cpu_us_p90"],
                                                              rr["cpu_us_mean"]))
    if checks:
        print()
        for m, ok in checks:
            print("CHECK %s: %s" % ("ok  " if ok else "FAIL", m))
    for m in notes:
        print("NOTE: " + m)

    if a.csv:
        with open(a.csv, "w", newline="") as f:
            wr = csv.DictWriter(f, fieldnames=COLS, extrasaction="ignore")
            wr.writeheader()
            for x in rows:
                wr.writerow({k: ("" if x.get(k) is None else (round(x[k], 4) if isinstance(x[k], float) else x[k]))
                             for k in COLS})
        # Always rewrite, header only when there are no rows, so no stale file from an earlier run survives.
        rp = os.path.splitext(a.csv)[0] + ".roles.csv"
        with open(rp, "w", newline="") as f:
            wr = csv.DictWriter(f, fieldnames=ROLE_COLS)
            wr.writeheader()
            for rr in role_rows:
                wr.writerow({k: (round(v, 2) if isinstance(v, float) else ("" if v is None else v))
                             for k, v in rr.items()})
    return 1 if failed or (multi_slot and not a.allow_multi_slot) else 0


if __name__ == "__main__":
    sys.exit(main())
