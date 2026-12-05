#!/bin/bash
set -u
inttag=hyp8-net-speedcfg2-speedduplex-pgo-build
wtag=hyp8-netwitness-netbootw31speedduplex
runs=/opt/testharness/runs
out=$runs/$wtag/output
mkdir -p "$out"
echo "watcher start $(date -u +%FT%TZ)"
for i in $(seq 1 240); do
  res=$runs/$inttag/output/results.json
  model=$runs/$inttag/output/model/Variane_testharness
  if [ -f "$res" ] && [ -x "$model" ] && grep -q '"status": "build_complete"' "$res"; then
    echo "build complete detected $(date -u +%FT%TZ)"
    export TH_OUT_DIR="$out"
    export HYP8_INT_TAG="$inttag"
    export HYP8_FW_SHA256=b8b863d08cf80118373a23876d01e3a137b5233282df421a5c328105023c589a
    export HYP8_TOHOST=0
    export HYP8_MAX_CYCLES=800000000
    export HYP8_PLUSARGS='+time_out=800000000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats'
    python3 /opt/testharness/runs/hyp8-netwitness-netbootw30corefix/scripts/run_hyp8_witness.py > "$out/launch.log" 2>&1
    rc=$?
    echo "launch rc=$rc $(date -u +%FT%TZ)"
    cat "$out/launch.log"
    exit $rc
  fi
  if [ -f "$res" ] && grep -q '"status": "build_failed"' "$res"; then
    echo "build failed; not launching"
    exit 2
  fi
  sleep 30
done
echo "timed out waiting for build"
exit 3
