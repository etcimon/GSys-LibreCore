#!/bin/bash
tail -5 /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/build-harness.log 2>/dev/null
echo "=== results.json ==="
python3 -c "import json;d=json.load(open('/opt/testharness/runs/hyp8-storamic-aggregate-t1/output/results.json'));print(d.get('status'), d.get('build',{}).get('rc'), d.get('build',{}).get('modelSha256','')[:16])" 2>/dev/null || echo "no results yet"
echo "=== procs ==="
pgrep -af "run_hyp8_integration|Variane_testharness|make -C" | grep -v pgrep | head -5
ls -la /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/model/Variane_testharness 2>/dev/null
