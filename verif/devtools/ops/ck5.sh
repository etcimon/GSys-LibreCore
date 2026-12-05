#!/bin/bash
for t in mc-pipefix-coh-t1 mc-pipefix-cov-t1; do
  echo "===== $t ====="
  python3 - "$t" <<'PY'
import json,sys
tag=sys.argv[1]
d=json.load(open(f'/opt/testharness/runs/{tag}/output/mc-directed-results.json'))
tests=d['tests']
items = tests.items() if isinstance(tests,dict) else [(c.get('name','?'),c) for c in tests]
for name,c in sorted(items):
    print(f"{str(name):34s} state={str(c.get('state')):10s} kind={str(c.get('kind')):8s} cycles={str(c.get('cycles')):>9} progExit={c.get('progExit')} held={c.get('heldMask')} ret={c.get('retiredMask')} verdict={len(c.get('verdict',[]))}")
    for v in (c.get('verdict') or [])[:2]:
        print('    ', str(v)[:150])
PY
done
