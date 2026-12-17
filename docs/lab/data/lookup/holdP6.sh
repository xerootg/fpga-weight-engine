#!/bin/bash
# P6: full-length reprints (to EOS), plain vs best, 3 alternating repeats
cd ~/lab/lookup
for r in 1 2 3; do
  ./bench.sh p6_base_r$r 18 2400 B_edit,B_doc
  env GGML_OP_OFFLOAD_MIN_BATCH=8 ./bench.sh p6_best_r$r 18 2400 B_edit,B_doc --spec-type ngram-simple,draft-mtp --spec-ngram-simple-size-n 6 --spec-draft-n-max 2
done
echo HOLDP6_DONE
