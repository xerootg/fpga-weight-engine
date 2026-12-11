#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Greedy reference outputs for the five lab prompts (code writing, code editing, tests, prose, tool call with
# schemas), 128 tokens each, one fresh process per prompt.
# Usage: refs.sh <fwe_ref binary> <label>      outputs: $OUTDIR/<label>/<prompt>.{tsv,last.f32,txt,log}
set -u
REF=$1; LABEL=$2
OUTDIR=${OUTDIR:-$HOME/m1s5/out}
PROMPTS=${PROMPTS:-$HOME/m1s5/prompts}
M=${MODEL:-$HOME/models/Qwen3.8-27B-UD-IQ4_XS.gguf}
mkdir -p "$OUTDIR/$LABEL"
rc=0
for p in A_new B_edit C_tests D_prose E_tool; do
    "$REF" -m "$M" -f "$PROMPTS/$p.txt" -o "$OUTDIR/$LABEL/$p" -n 128 -t 8 -c 4096 -ctk q8_0 \
        > "$OUTDIR/$LABEL/$p.log" 2>&1 || rc=1
    tail -1 "$OUTDIR/$LABEL/$p.log"
done
exit $rc
