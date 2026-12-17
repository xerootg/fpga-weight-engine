#!/bin/bash
# agent sessions with cache_prompt true; separates the prefill cost of MIN_BATCH=8 and of draft-mtp
cd ~/lab/lookup
for r in 1 2; do
  ./sess.sh s_plain_r$r
  env GGML_OP_OFFLOAD_MIN_BATCH=8 ./sess.sh s_mb8_r$r
  ./sess.sh s_mtp_r$r --spec-type draft-mtp --spec-draft-n-max 2
  env GGML_OP_OFFLOAD_MIN_BATCH=8 ./sess.sh s_best_r$r --spec-type ngram-simple,draft-mtp --spec-ngram-simple-size-n 6 --spec-draft-n-max 2
done
echo HOLDS_DONE
