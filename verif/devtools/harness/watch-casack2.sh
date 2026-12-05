#!/bin/bash
# Detached watcher for hyp8-casack2-aggregate-t1 build -> results.json.
# Loops the proxy; each round blocks remotely up to ~27 min waiting for
# results.json or all build procs to exit, then dumps compact status.
cd /mnt/e/cva6 || exit 1
OUT=/mnt/e/cva6/build-platform/workspace/build/casack2-watch.log

REMOTE='
R=/opt/testharness/runs/hyp8-casack2-aggregate-t1/output
state=""
for i in $(seq 1 27); do
  if [ -f "$R/results.json" ]; then state=results.json; break; fi
  if ! pgrep -f "hyp8-build-harness.sh|Variane_testharness|cc1plus|Vg6lc_testharness" >/dev/null 2>&1; then
    sleep 120
    if [ -f "$R/results.json" ]; then state=results.json; else state=procs_gone; fi
    break
  fi
  sleep 60
done
[ -z "$state" ] && state=still_running
echo "STATE=$state"
date -u +%FT%TZ
echo "results_json=$(test -f "$R/results.json" && echo yes || echo no)"
echo "gcda=$(find "$R/model/pgo" -name "*.gcda" 2>/dev/null | wc -l) p2log=$(test -f "$R/model/pgo-phase2.log" && echo yes || echo no)"
echo "sentinel_count=$(find "$R/model" -name "*sentinel*.json" 2>/dev/null | wc -l)"
echo "sentinel_bytes=$(find "$R/model" -name "*sentinel*.json" -printf "%s\n" 2>/dev/null | awk "{s+=\$1} END{print s+0}")"
tail -14 "$R/build-harness.log" 2>/dev/null
echo "--- results.json (head) ---"
head -120 "$R/results.json" 2>/dev/null
'

: > "$OUT"
for round in 1 2 3 4 5 6 7 8; do
  echo "===== ROUND $round start $(date -u +%FT%TZ) =====" >> "$OUT"
  python3 verif/regress/remote/testharness_proxy.py --timeout 1750 shell --allow-overlap "$REMOTE" >> "$OUT" 2>&1
  rc=$?
  echo "===== ROUND $round end rc=$rc $(date -u +%FT%TZ) =====" >> "$OUT"
  if grep -qE "STATE=(results\.json|procs_gone)" "$OUT"; then
    echo "WATCH_DONE $(date -u +%FT%TZ)" >> "$OUT"
    break
  fi
  sleep 10
done
echo "WATCH_EXIT $(date -u +%FT%TZ)" >> "$OUT"
