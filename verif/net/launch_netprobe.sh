#!/usr/bin/env bash
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Launch a long-running Linux virtio-net probe simulation on the testharness
# host. The script is intentionally small and idempotent: it refuses to start
# a duplicate process for the same output log.
#
# Environment:
#   TAG          required run tag
#   MODEL        required Variane_testharness path
#   FW           required fw_payload.elf path
#   MAX_CYCLES   default 300000000
#   EXTRA_ARGS   optional whitespace-separated simulator plusargs
#   OUT          default /opt/testharness/runs/$TAG/output
set -euo pipefail

TAG=${TAG:?set TAG to the netprobe run tag}
MODEL=${MODEL:?set MODEL to the Variane_testharness executable}
FW=${FW:?set FW to fw_payload.elf}
MAX_CYCLES=${MAX_CYCLES:-300000000}
TOHOST_ADDR=${TOHOST_ADDR:-0}
EXTRA_ARGS=${EXTRA_ARGS:-}
OUT=${OUT:-/opt/testharness/runs/$TAG/output}
LOG=$OUT/run-hyp8.log
PIDFILE=$OUT/netprobe.pid

mkdir -p "$OUT"
test -x "$MODEL"
test -s "$FW"

if [[ -f $PIDFILE ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
  echo "netprobe already running pid=$(cat "$PIDFILE") tag=$TAG"
  exit 0
fi

if [[ -f $LOG ]]; then mv "$LOG" "$OUT/run-hyp8-prev.log"; fi
# Keep periodic simulation progress visible in the log even when a quiet probe
# emits little UART output. stdbuf affects the simulator process only; it is a
# no-op for DUT behavior.
if command -v stdbuf >/dev/null 2>&1; then
  LAUNCH_CMD=(stdbuf -oL -eL "$MODEL")
else
  LAUNCH_CMD=("$MODEL")
fi
nohup "${LAUNCH_CMD[@]}" +tohost_addr="$TOHOST_ADDR" +debug_disable \
  +max-cycles="$MAX_CYCLES" +time_out="$MAX_CYCLES" \
  +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 \
  $EXTRA_ARGS "$FW" >"$LOG" 2>&1 &
pid=$!
echo "$pid" >"$PIDFILE"
echo "netprobe started pid=$pid tag=$TAG log=$LOG max_cycles=$MAX_CYCLES"
