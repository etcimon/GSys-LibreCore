#!/bin/bash
for t in mc-pipefix-coh-t1 mc-pipefix-cov-t1; do
  echo "===== $t ====="
  python3 - "$t" <<'PY'
import json,sys
tag=sys.argv[1]
d=json.load(open(f'/opt/testharness/runs/{tag}/output/mc-directed-results.json'))
print('top-type:',type(d).__name__)
if isinstance(d,dict):
    print('keys:',list(d.keys())[:15])
    # find the case dict
    for k,v in d.items():
        if isinstance(v,dict) and 'state' in v:
            print('case-entry key:',k); break
    if isinstance(d.get('cases'),dict):
        cases=d['cases']
    elif isinstance(d.get('results'),dict):
        cases=d['results']
    else:
        cases={k:v for k,v in d.items() if isinstance(v,dict) and 'state' in v}
    for name,c in sorted(cases.items()):
        print(f"{name:34s} state={str(c.get('state')):10s} cycles={c.get('cycles','?')} progExit={c.get('progExit')} held={c.get('heldMask')} ret={c.get('retiredMask')}")
elif isinstance(d,list):
    for c in d:
        print(c.get('name'), c.get('state'), c.get('cycles'))
PY
done
