#!/bin/bash
python3 << 'PY'
import json
d=json.load(open('/opt/testharness/runs/hyp8-storamic-aggregate-t1/output/results.json'))
print('status:',d.get('status'))
def walk(o,p=''):
    if isinstance(o,dict):
        for k,v in o.items():
            if any(s in k.lower() for s in ('error','fail','rc','reason','status','log')) and not isinstance(v,(dict,list)):
                print(f'{p}{k} = {str(v)[:200]}')
            else: walk(v,p+k+'.')
    elif isinstance(o,list):
        for i,v in enumerate(o[:5]): walk(v,p+f'[{i}].')
walk(d)
PY
echo "=== make still running? ==="
pgrep -af "make -C.*storamic|run_hyp8_integration" | grep -v pgrep | head -3
echo "=== phase2 build log errors ==="
grep -nE "Error|error:|FAILED|undefined|no member" /opt/testharness/runs/hyp8-storamic-aggregate-t1/output/model/build.log | tail -30
