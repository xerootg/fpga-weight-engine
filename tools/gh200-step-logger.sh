#!/usr/bin/env bash
# Heavy-step guard + decode-speed logger (runs on the GH200, read-only toward production).
# Args: <run_dir> <step_name>
# Samples free -g + /proc/pressure/memory every 10 s into mem-<step>.log.
# Samples the GLM server's existing journal timing lines ("eval time ... tokens per second")
# every 10 min into decode-<step>.log, computing the median tok/s over the sample window.
# Exit 1 if MemAvailable < 20 GiB or PSI-mem some avg10 > 20 (caller must kill the run).
set -eu
dir="$1"; step="$2"
mem_log="$dir/mem-$step.log"
dec_log="$dir/decode-$step.log"
dec_raw="$dir/decode-raw-$step.log"
: > "$mem_log"; : > "$dec_raw"
while :; do
  ts=$(date -u +%FT%T)
  avail=$(awk '/MemAvailable/ {print $2}' /proc/meminfo)
  avail_gib=$((avail / (1024*1024)))
  psi=$(awk '/some avg10/ {print $4}' /proc/pressure/memory)
  echo "$ts MemAvailable_GiB=$avail_gib PSI_some_avg10=$psi" >> "$mem_log"
  if [ "$avail_gib" -lt 20 ] || awk -v p="$psi" 'BEGIN{exit !(p>20)}'; then
    echo "$ts GUARD: breach (MemAvailable_GiB=$avail_gib PSI=$psi)" >> "$mem_log"
    exit 1
  fi
  sleep 10
done &
mempid=$!
trap 'kill $mempid 2>/dev/null || true' EXIT
while :; do
  # Read-only scrape of the server journal's timing lines; never sends it anything.
  # Read-only scrape of the llama-server pod log's own timing lines; never sends it anything.
  sudo tail -c 4000000 /var/log/pods/kimi-k3_glm53-gh200-867cc754c8-9hsjx_2973158c-a0e2-4d36-823a-37ae9f211544/llama-server/0.log 2>/dev/null \
    | grep -oE "[0-9.]+ tokens per second" \
    | tail -400 >> "$dec_raw" || true
  ts=$(date -u +%FT%T)
  n=$(wc -l < "$dec_raw")
  if [ "$n" -gt 0 ]; then
    med=$(tail -200 "$dec_raw" | grep -oE "[0-9.]+$" | sort -g | awk '{v[NR]=$1} END{print v[int((NR+1)/2)]}')
    echo "$ts median_tok_s=$med samples=$n" >> "$dec_log"
  else
    echo "$ts median_tok_s=none samples=0" >> "$dec_log"
  fi
  sleep 600
done
