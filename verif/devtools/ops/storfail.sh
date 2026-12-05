#!/bin/bash
python3 -c "
import json
d=json.load(open('/opt/testharness/runs/hyp8-storamic-aggregate-t1/output/results.json'))
print('status:',d.get('status'))
b=d.get('build',{})
print('build.rc:',b.get('rc'))
print('build keys:',[k for k in b if 'rror' in k or 'ail' in k or 'og' in k])
print('harnessLog:',b.get('harnessLog'),'buildLog:',b.get('buildLog'))
for k in ('error','errors','failed','reason','stderr'):
    if k in d or k in b: print(k, str(d.get(k) or b.get(k))[:500])
"
echo "=== build.log tail ==="
tail -40 /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/model/build.log 2>/dev/null
echo "=== harness log tail ==="
tail -20 /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/build-harness.log 2>/dev/null
