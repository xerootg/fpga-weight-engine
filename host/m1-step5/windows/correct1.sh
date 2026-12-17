#!/bin/bash
# correctness window: hook build with the hook off, on (chosen shares) and on with per-row verification,
# five prompts x 128 tokens each, compared bit for bit with the baseline reference run base_a.
# Exits nonzero if any reference run fails, any comparison differs, any hook log holds a FATAL, or a log is unreadable.
cd ~/m1s5 || exit 1
F=~/m1s5/fwe/host
REF=/home/xero/m1s5/bin-hook/fwe_ref
rc=0
echo "poll_mode $(cat /sys/module/xdma/parameters/poll_mode)"
bash $F/m1-step5/refs.sh $REF hook_off || { echo "refs hook_off FAILED"; rc=1; }
env FWE_ENABLE=1 FWE_SHARE_GATE=0.085 FWE_SHARE_UP=0.095 FWE_SHARE_DOWN=0.085 bash $F/m1-step5/refs.sh $REF hook_on \
    || { echo "refs hook_on FAILED"; rc=1; }
env FWE_ENABLE=1 FWE_SHARE_GATE=0.085 FWE_SHARE_UP=0.095 FWE_SHARE_DOWN=0.085 FWE_VERIFY=1 bash $F/m1-step5/refs.sh $REF hook_verify \
    || { echo "refs hook_verify FAILED"; rc=1; }
for l in hook_off hook_on hook_verify; do
    echo "== base_a vs $l"
    python3 $F/llama-ref/compare.py out/base_a out/$l || { echo "compare $l FAILED"; rc=1; }
done
grep -h "verify:" out/hook_verify/*.log || { echo "no verify summary in out/hook_verify"; rc=1; }
grep -h "^  ffn_" out/hook_on/A_new.log
grep -h "fingerprint checks" out/hook_on/A_new.log
for f in out/hook_on/*.log out/hook_verify/*.log; do
    [ -r "$f" ] || { echo "unreadable log $f"; rc=1; continue; }
    n=$(grep -c FATAL "$f")
    [ "$n" = 0 ] || { echo "$f: $n FATAL"; rc=1; }
done
[ $rc = 0 ] && echo "no FATAL, correct1 PASS" || echo "correct1 FAIL"
exit $rc
