#!/bin/bash
# Runs the tk_bench matrix. Call inside the model lock (it saturates the CPU and would perturb other runs).
cd ~/lab/round2/tk
OUT=${1:-tk.csv}
NS=1,2,3,4,5,6,8,12,16
echo "type,k_in,m,threads,buft,n,med_ms,min_ms,max_ms,gbps" > $OUT
for th in ${THREADS:-8 12 16 20}; do
  for shape in "5120 17408" "17408 5120"; do
    for ty in iq4_xs q4_k q4_0 iq4_nl q8_0 q6_k; do
      echo "# load $(cut -d' ' -f1-3 /proc/loadavg) $ty $shape t$th" >&2
      timeout 300 ./tk_bench $ty $shape $th 0 $NS 7 >> $OUT
      case $ty in q4_k|q4_0|iq4_nl) timeout 300 ./tk_bench $ty $shape $th 1 $NS 7 2>/dev/null >> $OUT;; esac
    done
  done
done
