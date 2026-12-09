#!/bin/bash
# usage: run.sh MEMMAX TIMEOUT_S CMD...   -> serialized, memory-capped run
mem=$1; to=$2; shift 2
exec flock /tmp/llm.lock sudo systemd-run --uid=xero --gid=xero --wait --pipe -q -p MemoryMax=$mem -p MemorySwapMax=0 --working-directory=$HOME/lab/lookup bash -lc "timeout $to $*"
