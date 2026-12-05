#!/bin/bash
echo "=== leaf ckpt-w2 progress ==="
ls -la /opt/testharness/runs/storamic-056099bf7707/work/native-ckpt-w2/src/*.log /opt/testharness/runs/storamic-056099bf7707/output/*.log 2>/dev/null | head -5
find /opt/testharness/runs/storamic-056099bf7707 -name "*.log" -newermt "-10 minutes" 2>/dev/null | head -5
for f in $(find /opt/testharness/runs/storamic-056099bf7707 -name "run*.log" -o -name "*ckpt*.log" 2>/dev/null | head -3); do echo "--- $f"; tail -5 "$f"; done
echo "=== ckpt model binary check ==="
ls -la /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/model/Variane_testharness
python3 -c "import json;d=json.load(open('/opt/testharness/runs/hyp8-storamic-aggregate-t1/output/results.json'));b=d['build'];print('sha:',b.get('modelSha256','')[:20],'pgo:',b.get('simPgoApplied'),'tuning:',b.get('nativeTuning',{}).get('profile'))"
