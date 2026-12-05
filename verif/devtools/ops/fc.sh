#!/bin/bash
for t in mc-pipefix-smpfix-t1 mc-pipefix-brfix-t1; do
  echo "===== $t ====="
  tail -6 /opt/testharness/runs/$t/output/mc_*.log 2>/dev/null | grep -vE "^\[rob\]|^\[boot\]" | tail -6
  ls /opt/testharness/runs/$t/output/*results*.json 2>/dev/null
done
