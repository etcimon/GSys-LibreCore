#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
# Arm the three casack2-4b `after` hooks on the exact casack2-4a record.
# Each hook polls ONLY that nonce-scoped record and launches its command
# detached exactly once (O_EXCL marker) when the record reaches `passed`.
set -uo pipefail
cd /mnt/e/cva6

REC=/mnt/e/cva6/build-platform/workspace/build/fixval-status/casack2-4a-3895fea6b8a2.json
GATE=verif/regress/remote/hyp8/hyp8_fixval_gate.py
STATUS=build-platform/workspace/build/fixval-status
EXPECT="mc-casack2-cas-t1,mc-casack2-amo-t1"
INT=hyp8-casack2-aggregate-t1

PLUS4B="+rvfi_cycle_stamp +hang_dump=8000 +stall_census +smt_stats +smt_progress +smt_cyc_progress=50000"

# --- boot witness (functional milestone probe; NOT a throughput measurement) --
setsid nohup python3 "$GATE" after \
  --status "$REC" --expect-int "$INT" --expect-suites "$EXPECT" \
  --launch-id boot --timeout 28800 --interval 30 -- \
  env INT="$INT" CPI=10000 \
      "EXTRA=+smt_quant_probe +smt_quant_lo=224000 +smt_quant_hi=232000" \
      bash .devin-tmp/bootprobe.sh hyp8-bootprobe-casack2-t1 400000 \
  > "$STATUS/casack2-4a.after-boot.log" 2>&1 < /dev/null &
echo "boot after pid=$!"

# --- 4b L3 gate campaign -----------------------------------------------------
setsid nohup python3 "$GATE" after \
  --status "$REC" --expect-int "$INT" --expect-suites "$EXPECT" \
  --launch-id l3 --timeout 28800 --interval 30 -- \
  python3 "$GATE" run --campaign casack2-4b-l3 --int "$INT" \
      --suite "mc-casack2-l3-t1:2500000:mc_l3_stride_scan" \
      --plusargs "$PLUS4B" \
  > "$STATUS/casack2-4a.after-l3.log" 2>&1 < /dev/null &
echo "l3 after pid=$!"

# --- 4b L2-hot gate campaign -------------------------------------------------
setsid nohup python3 "$GATE" after \
  --status "$REC" --expect-int "$INT" --expect-suites "$EXPECT" \
  --launch-id l2hot --timeout 28800 --interval 30 -- \
  python3 "$GATE" run --campaign casack2-4b-l2hot --int "$INT" \
      --suite "mc-casack2-l2hot-t1:3000000:mini_l2_hot_scan" \
      --plusargs "$PLUS4B" \
  > "$STATUS/casack2-4a.after-l2hot.log" 2>&1 < /dev/null &
echo "l2hot after pid=$!"
