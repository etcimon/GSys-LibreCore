#!/bin/bash
for t in mc-pipefix-smpfix-t1 mc-pipefix-brfix-t1; do
  echo "===== $t ====="
  for f in /opt/testharness/runs/$t/output/*.log; do
    case "$f" in *gcc*) continue;; esac
    echo "--- $(basename $f) $(wc -l < $f) lines"
    grep -vE "rob\]|boot\]|l2-stall" "$f" | tail -8
  done
  ls /opt/testharness/runs/$t/output/mc-directed-results.json 2>/dev/null && python3 -c "import json;d=json.load(open('/opt/testharness/runs/$t/output/mc-directed-results.json'));[print(k,v.get('state'),v.get('cycles')) for k,v in d.get('tests',{}).items()]" 2>/dev/null
done
