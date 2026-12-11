#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# One measurement window on seattle-4: take the lab model lock, record the box state, stop the production
# llama-server (it holds the GPU), run the command in a 22 GB systemd scope as root (the hook needs /dev/xdma0_*),
# restart production whatever happens, and record the state again.
# Usage: window.sh <label> <command...>      log: $LOGDIR/<label>.window.log (LOGDIR defaults to ~/m1s5/logs)
set -u
LABEL=$1; shift
LOGDIR=${LOGDIR:-$HOME/m1s5/logs}
mkdir -p "$LOGDIR"
W=$LOGDIR/$LABEL.window.log
UNIT=fwe-window-$LABEL-$$
rc=
state() {
    echo "--- state $1 $(date -u +%FT%TZ)"
    echo "loadavg: $(cut -d' ' -f1-3 /proc/loadavg)"
    echo "top cpu: $(ps -eo pcpu,comm --sort=-pcpu | sed -n 2,6p | tr -s ' ' | tr '\n' ';')"
    echo "llama-fpga: $(systemctl is-active llama-fpga)"
    echo "gpu: $(nvidia-smi --query-gpu=memory.used,memory.total,temperature.gpu --format=csv,noheader 2>&1)"
    echo "cptc/parallel worker processes on this host: $(pgrep -af 'cptc' | grep -v pgrep | wc -l) (the CPTC worker runs in the agent container, not here)"
    echo "frozen systemd scopes: $(systemctl list-units --type=scope --state=frozen --no-legend 2>/dev/null | wc -l)"
}
# Runs on every exit, including a signal during the measurement: stop the measurement unit if it is still there,
# restart production, record the state, then release the lock. Installed before production is stopped.
cleanup() {
    trap - EXIT INT TERM
    {
        echo "command exit code: ${rc:-interrupted}"
        if systemctl is-active --quiet "$UNIT.service" 2>/dev/null; then
            echo "measurement unit $UNIT still running: stopping it"
            sudo systemctl stop "$UNIT.service"
        fi
        for i in $(seq 1 60); do systemctl is-active --quiet "$UNIT.service" 2>/dev/null || break; sleep 1; done
        echo "measurement unit: $(systemctl is-active "$UNIT.service" 2>/dev/null)"
        sudo systemctl reset-failed "$UNIT.service" 2>/dev/null
        sudo chown -R "$(id -u):$(id -g)" "$LOGDIR" "$HOME/m1s5/out" 2>/dev/null
        sudo systemctl start llama-fpga
        for i in $(seq 1 120); do curl -s -m 2 localhost:8090/health | grep -q ok && break; sleep 2; done
        state after
        echo "health: $(curl -s -m 2 localhost:8090/health)"
    } >> "$W" 2>&1
    flock -u 9
    exit "${rc:-130}"
}
exec 9>/tmp/llm.lock
flock 9
trap cleanup EXIT INT TERM
{
    echo "=== window $LABEL: $*"
    state before
    sudo systemctl stop llama-fpga
    for i in $(seq 1 30); do pgrep -f 'llama-server.*8090' >/dev/null || break; sleep 1; done
    state stopped
} >> "$W" 2>&1
# shellcheck disable=SC2086
sudo systemd-run --wait --pipe -q --unit="$UNIT" -p MemoryMax=22G -p MemorySwapMax=0 \
    --working-directory="$HOME/m1s5" --setenv=HOME="$HOME" --setenv=LOGDIR="$LOGDIR" ${WINDOW_ENV:-} "$@"
rc=$?
exit $rc
