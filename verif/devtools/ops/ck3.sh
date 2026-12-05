#!/bin/bash
for t in mc-pipefix-coh-t1 mc-pipefix-cov-t1; do
  echo "===== $t ====="
  python3 - "$t" <<'PY'
import json,sys
tag=sys.argv[1]
d=json.load(open(f'/opt/testharness/runs/{tag}/output/mc-directed-results.json'))
cases = d.get('cases', d)
for name,c in sorted(cases.items()):
    if not isinstance(c,dict) or 'state' not in c: continue
    print(f"{name:34s} state={c.get('state','?'):10s} cycles={c.get('cycles','?'):>9} progExit={c.get('progExit')} verdict_n={len(c.get('verdict',[]))}")
PY
done
