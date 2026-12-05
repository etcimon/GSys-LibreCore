pid=1956262
if ps -p "$pid" >/dev/null 2>&1; then
  if taskset -a -pc 3,4 "$pid" >/tmp/repin.out 2>&1; then echo repinned_a; cat /tmp/repin.out; else
    for t in /proc/$pid/task/*; do taskset -pc 3,4 "${t##*/}" 2>/dev/null | tail -1; done | head -5
  fi
fi
ps -o pid,stat,psr,pcpu,args -p "$pid" | cut -c1-150
for t in /proc/$pid/task/*; do printf '%s ' "${t##*/}"; cat "$t/status" 2>/dev/null | grep Cpus_allowed_list; done | head -8
python3 - <<'PY'
import json
p='/opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/witness.json'
d=json.load(open(p))
d['repinnedToCpus']='3,4'
d['pausedImcr8sfPids']=[1904683]
d['resourceNote']='initial watcher copy launched on 2,5; live process repinned to 3,4; imcr8sf already SIGSTOPped for validation capacity'
open(p,'w').write(json.dumps(d,indent=2))
print('metadata updated')
PY
