#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
# Wait for the 4a fixval-chain (mc-casack2-cas-t1 + mc-casack2-amo-t1) to write
# FIXVAL_DONE, then launch the three 4b jobs detached:
#   - boot probe witness (run_hyp8_witness.py)
#   - mc_l3_stride_scan fixval
#   - mini_l2_hot_scan fixval
cd /mnt/e/cva6 || exit 1
INT=hyp8-casack2-aggregate-t1
FLOG=/mnt/e/cva6/build-platform/workspace/build/fixval-$INT.log
OUT=/mnt/e/cva6/build-platform/workspace/build/launch-4b.log
PA="+rvfi_cycle_stamp +hang_dump=8000 +stall_census +smt_stats +smt_progress +smt_cyc_progress=50000"
BW=/mnt/e/cva6/build-platform/workspace/build

# Wait for 4a FIXVAL_DONE (first occurrence = the 4a chain; 4b not yet launched).
# Bail early if the 4a chain process disappears without writing FIXVAL_DONE.
seen=0
for i in $(seq 1 720); do
  if grep -q "FIXVAL_DONE" "$FLOG" 2>/dev/null; then seen=1; break; fi
  # 4a chain uniquely carries the mc-casack2-amo-t1 arg; if it is gone and no
  # FIXVAL_DONE was written, the chain died -> do not launch 4b.
  if ! pgrep -f "mc-casack2-amo-t1" >/dev/null 2>&1; then
    # give a short grace in case FIXVAL_DONE is being written right now
    sleep 20
    grep -q "FIXVAL_DONE" "$FLOG" 2>/dev/null && { seen=1; break; }
    echo "$(date -u +%FT%TZ) ABORT: 4a chain gone, no FIXVAL_DONE" >> "$OUT"
    exit 1
  fi
  sleep 30
done
[ "$seen" = 1 ] || { echo "$(date -u +%FT%TZ) ABORT: timeout waiting FIXVAL_DONE" >> "$OUT"; exit 1; }
echo "$(date -u +%FT%TZ) 4a FIXVAL_DONE observed; launching 4b trio" >> "$OUT"

# 1) boot probe witness (needs results.json, present post-4a)
INT=$INT CPI=10000 EXTRA="+smt_quant_probe +smt_quant_lo=224000 +smt_quant_hi=232000" \
  setsid nohup bash .devin-tmp/bootprobe.sh hyp8-bootprobe-casack2-t1 400000 \
  > "$BW/bootprobe-4b.out" 2>&1 < /dev/null &
echo "$(date -u +%FT%TZ) bootprobe pid=$!" >> "$OUT"

# 2) L3 stride scan fixval
FIXVAL_PLUSARGS="$PA" setsid nohup bash build-platform/workspace/build/fixval-chain.sh \
  "$INT" mc-casack2-l3-t1 2500000 mc_l3_stride_scan \
  > "$BW/fixval-l3-4b.out" 2>&1 < /dev/null &
echo "$(date -u +%FT%TZ) l3 pid=$!" >> "$OUT"

# 3) L2 hot scan fixval
FIXVAL_PLUSARGS="$PA" setsid nohup bash build-platform/workspace/build/fixval-chain.sh \
  "$INT" mc-casack2-l2hot-t1 3000000 mini_l2_hot_scan \
  > "$BW/fixval-l2hot-4b.out" 2>&1 < /dev/null &
echo "$(date -u +%FT%TZ) l2hot pid=$!" >> "$OUT"

echo "$(date -u +%FT%TZ) 4B_TRIO_LAUNCHED" >> "$OUT"
