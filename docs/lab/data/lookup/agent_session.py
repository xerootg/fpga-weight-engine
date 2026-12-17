#!/usr/bin/env python3
"""Multi-turn agent session against llama-server with cache_prompt true, plus single-shot prefill probes.

usage: agent_session.py PORT TAG OUTCSV PROMPTS_DIR
Rows: tag,kind,turn,prompt_n,cache_n,prompt_ms,predicted_n,predicted_ms,draft_n,draft_acc,wall_s,md5,call
kind=probe: E_tool prompt, cache_prompt false, n_predict 1 (pure prefill, 3 repeats)
kind=turn : a 6-turn tool-use session; the tool results are canned and depend only on the tool name, so the
            transcript is deterministic per config as long as the model's calls are.
call      : the turn's tool call: ok, none, or invalid (not a strict JSON object with a string name and object
            arguments; the model gets an error result). The archived agent.csv rows predate this column.
"""
import hashlib, json, sys, time, urllib.request, os
port, tag, outcsv, pdir = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
URL = f"http://127.0.0.1:{port}/completion"
src = open(os.path.join(pdir, "jobqueue.py")).read()

def post(body):
    req = urllib.request.Request(URL, json.dumps(body).encode(), {"Content-Type": "application/json"})
    t0 = time.time(); d = json.load(urllib.request.urlopen(req, timeout=1500)); return d, time.time() - t0

out = open(outcsv, "a")
def row(kind, turn, d, wall, call=""):
    t = d["timings"]
    md5 = hashlib.md5(d["content"].encode()).hexdigest()[:12]
    s = (f"{tag},{kind},{turn},{t['prompt_n']},{t.get('cache_n', -1)},{t['prompt_ms']:.0f},{t['predicted_n']},"
         f"{t['predicted_ms']:.0f},{t.get('draft_n', 0)},{t.get('draft_n_accepted', 0)},{wall:.2f},{md5},{call}")
    print(s, flush=True); out.write(s + "\n"); out.flush()

base = json.load(open(os.path.join(pdir, "E_tool.json")))["prompt"]
gen = {"temperature": 0, "top_k": 1, "seed": 1}
for i in range(3):
    d, w = post(dict(prompt=base, n_predict=1, cache_prompt=False, **gen)); row("probe", i, d, w)

TEST_OUT = ("$ python -m pytest -q\n....F.\nFAILED test_jobqueue.py::test_priority_order - AssertionError: "
            "expected job 3 before job 1\n1 failed, 5 passed in 0.41s")
def _not_json(name):
    raise ValueError(f"{name} is not JSON")

def parse_call(txt, closed):
    # (status, name); closed: generation stopped at the closing tag, which the server leaves out of the content
    i = txt.find("<tool_call>")
    if i < 0: return "none", None
    if not closed: return "invalid", None
    try:
        obj = json.loads(txt[i + len("<tool_call>"):], parse_constant=_not_json)
    except ValueError:
        return "invalid", None
    if not (isinstance(obj, dict) and isinstance(obj.get("name"), str) and isinstance(obj.get("arguments"), dict)):
        return "invalid", None
    return "ok", obj["name"]

def tool_result(status, name):
    if status == "invalid": return "error: the tool call is not a JSON object with name and arguments"
    if name == "read_file": return src
    if name == "edit_file": return "OK: 1 replacement in jobqueue.py"
    if name == "run_shell": return TEST_OUT
    return "error: no tool call found"

ctx = base
for turn in range(6):
    d, w = post(dict(prompt=ctx, n_predict=600, cache_prompt=True, stop=["</tool_call>", "<|im_end|>"], **gen))
    txt = d["content"]
    status, name = parse_call(txt, d.get("stopping_word") == "</tool_call>")
    row("turn", turn, d, w, status)
    if "<tool_call>" in txt:
        txt += "</tool_call>"
    ctx += txt + "<|im_end|>\n<|im_start|>user\n<tool_response>\n" + tool_result(status, name) + \
           "\n</tool_response><|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
