#!/bin/bash
echo "=== storamic build ==="
pgrep -af "run_hyp8_integration|make -C.*storamic" | grep -v pgrep | wc -l
stat -c "%y" /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/results.json 2>/dev/null
tail -3 /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/build-harness.log
echo "=== fix-checks ==="
for t in mc-pipefix-smpfix-t1 mc-pipefix-brfix-t1; do
  for f in /opt/testharness/runs/$t/output/mc_*.log; do
    case "$f" in *gcc*) continue;; esac
    echo "$t $(basename $f): $(wc -l < $f) lines, last: $(grep -vE 'rob\]|boot\]|l2-stall' $f | tail -1 | cut -c1-140)"
  done
done
echo "=== boot witness ==="
grep cycprog /opt/testharness/runs/hyp8-bootprobe-pipefix-2m/output/run-hyp8.log | tail -4 | sed 's/.*scope=[^ ]* //'
