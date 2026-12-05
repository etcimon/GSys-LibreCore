tag=hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr-800
pid=$(python3 - <<'PY'
import json
print(json.load(open('/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr-800/output/witness.json'))['pid'])
PY
)
echo pid=$pid
taskset -pc 3,4 $pid
python3 - <<'PY'
from pathlib import Path
old='hyp8-bootwitness-camref-openwrtinitxrdzfast0imc-800'
new='hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr-800'
for f in ['/tmp/auto-ingest-active.sh','/tmp/autostop-canonical.py','/tmp/bootwatch_active.py']:
 p=Path(f);s=p.read_text()
 if new not in s:
  s=s.replace(old,new)
  p.write_text(s)
 print(f,'has_new',new in p.read_text(),'has_old',old in p.read_text())
PY
# restart Python watchers by numeric pid so they reload the edited tag list
for pid in $(ps -eo pid,args|awk '/bootwatch_active.py|autostop-canonical.py/ && !/awk/ {print $1}'); do kill "$pid" 2>/dev/null || true; done
sleep 1
nohup python3 /tmp/bootwatch_active.py >/tmp/bootwatch_active.out 2>&1 </dev/null & echo bootwatch=$!
nohup python3 /tmp/autostop-canonical.py >/tmp/autostop-canonical.out 2>&1 </dev/null & echo autostop=$!
sleep 1
ps -eo pid,stat,%cpu,psr,args -p $pid | cut -c1-160
ps -eo pid,args|grep -E 'bootwatch_active|autostop-canonical'|grep -v grep
