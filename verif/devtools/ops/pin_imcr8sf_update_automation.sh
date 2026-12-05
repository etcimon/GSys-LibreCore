tag=hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800
wpid=$(python3 - <<'PY'
import json
print(json.load(open('/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800/output/witness.json'))['pid'])
PY
)
echo witness_pid=$wpid
taskset -pc 3,4 $wpid | tail -1
python3 - <<'PY'
from pathlib import Path
old='hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8-800'
new='hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800'
for f in ['/tmp/auto-ingest-active.sh','/tmp/autostop-canonical.py','/tmp/bootwatch_active.py']:
 p=Path(f);s=p.read_text()
 if new not in s:s=s.replace(old,new);p.write_text(s)
 print(f,'has_new',new in p.read_text(),'has_old',old in p.read_text())
PY
for x in $(ps -eo pid,args|awk '/bootwatch_active.py|autostop-canonical.py/ && !/awk/ {print $1}'); do kill "$x" 2>/dev/null || true; done
sleep 1
nohup python3 /tmp/bootwatch_active.py >/tmp/bootwatch_active.out 2>&1 </dev/null & bw=$!
nohup python3 /tmp/autostop-canonical.py >/tmp/autostop-canonical.out 2>&1 </dev/null & as=$!
echo bootwatch=$bw autostop=$as
ps -o pid,stat,%cpu,psr,nlwp,args -p "$wpid" | cut -c1-170
ps -o pid,args -p "$bw,$as" 2>/dev/null | cat
