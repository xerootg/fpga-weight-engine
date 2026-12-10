#!/usr/bin/env python3
"""Offline byte-level BPE tokenizer for the qwen35 vocab (tokens + merges dumped from the GGUF to vocab.json).

Used to tokenize corpora and transformed text without loading the model. Checked token-for-token against the
server's /tokenize output on the prompt suite (see __main__).
"""
import json, sys, functools
import regex

PAT = regex.compile(r"""(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?[\p{L}\p{M}]+|\p{N}| ?[^\s\p{L}\p{M}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+""")


def bytes_to_unicode():
    bs = list(range(ord("!"), ord("~") + 1)) + list(range(ord("¡"), ord("¬") + 1)) + list(range(ord("®"), ord("ÿ") + 1))
    cs = bs[:]
    n = 0
    for b in range(256):
        if b not in bs:
            bs.append(b); cs.append(256 + n); n += 1
    return dict(zip(bs, map(chr, cs)))


class BPE:
    def __init__(self, path):
        v = json.load(open(path))
        self.tok2id = {t: i for i, t in enumerate(v["tokens"])}
        self.ranks = {tuple(m.split(" ", 1)): i for i, m in enumerate(v["merges"])}
        self.b2u = bytes_to_unicode()
        self.specials = sorted([t for t in v["tokens"] if (t.startswith("<|") and t.endswith("|>")) or
                                regex.fullmatch(r"</?(think|tool_call|tool_response|tools)>", t)], key=len, reverse=True)

    @functools.lru_cache(maxsize=200000)
    def _word(self, w):
        parts = list(w)
        while len(parts) > 1:
            best = None
            for i in range(len(parts) - 1):
                r = self.ranks.get((parts[i], parts[i + 1]))
                if r is not None and (best is None or r < best[0]):
                    best = (r, i)
            if best is None:
                break
            i = best[1]
            parts[i:i + 2] = [parts[i] + parts[i + 1]]
        return tuple(self.tok2id[p] for p in parts)

    def encode(self, text, parse_special=False):
        out = []
        segs = [text]
        if parse_special:
            segs = regex.split("(" + "|".join(regex.escape(s) for s in self.specials) + ")", text)
        for seg in segs:
            if not seg:
                continue
            if parse_special and seg in self.specials:
                out.append(self.tok2id[seg]); continue
            for m in PAT.findall(seg):
                out.extend(self._word("".join(self.b2u[b] for b in m.encode("utf-8"))))
        return out


if __name__ == "__main__":
    import glob, os
    bpe = BPE(sys.argv[1])
    d = sys.argv[2]
    pdir = os.path.join(os.path.dirname(os.path.abspath(__file__)), "prompts")
    for p in sorted(glob.glob(d + "/prompt_tokens.*.json")):
        name = p.split("prompt_tokens.")[1][:-5]
        ref = json.load(open(p))
        got = bpe.encode(json.load(open(f"{pdir}/{name}.json"))["prompt"], parse_special=True)
        print(name, "MATCH" if got == ref else f"DIFF len {len(got)} vs {len(ref)}")
    for p in sorted(glob.glob(d + "/base.*.json")):
        o = json.load(open(p))
        got = bpe.encode(o["content"])
        print(os.path.basename(p), "MATCH" if got == o["tokens"] else f"retokenized differs ({len(got)} vs {len(o['tokens'])})")
