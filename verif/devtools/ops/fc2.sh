#!/bin/bash
for t in mc-pipefix-smpfix-t1 mc-pipefix-brfix-t1; do
  echo "===== $t ====="
  find /opt/testharness/runs/$t/output -name "*.log" -newermt "-30 minutes" 2>/dev/null
  for f in /opt/testharness/runs/$t/output/*.log; do
    echo "--- $f ($(wc -l < $f) lines)"
    tail -4 "$f" | grep -vE "rob\]|boot\]"
  done
done
