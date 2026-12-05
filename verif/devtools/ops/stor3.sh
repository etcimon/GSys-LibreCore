#!/bin/bash
echo "=== storamic procs ==="
pgrep -af "run_hyp8_integration|make -C.*storamic-aggregate" | grep -v pgrep | awk '{print $1, $2, $3}' | head -4
echo "=== build.log mtime + tail ==="
stat -c "%y %s" /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/model/build.log
tail -5 /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/model/build.log
echo "=== objects done estimate ==="
ls /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/model/*.o 2>/dev/null | wc -l
echo "=== results.json status/mtime ==="
stat -c "%y" /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/results.json
python3 -c "import json;print(json.load(open('/opt/testharness/runs/hyp8-storamic-aggregate-t1/output/results.json')).get('status'))" 2>/dev/null
