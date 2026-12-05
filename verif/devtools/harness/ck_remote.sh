#!/bin/bash
for t in mc-pipefix-coh-t1 mc-pipefix-cov-t1 mc-pipefix-fp-t1 hyp8-bootprobe-pipefix-2m hyp8-storamic-aggregate-t1; do
  echo "== $t"
  ls /opt/testharness/runs/$t/output/*results*.json 2>/dev/null | head -3
  pgrep -af "runs/$t" | grep -v pgrep | head -3
done
echo "== runners"
pgrep -af "run_hyp8|Variane_testharness" | grep -v pgrep | head -15
