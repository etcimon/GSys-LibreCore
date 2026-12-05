TAG=hyp8-bootwitness-camref-openwrtinitblj12r2-800
OUT=/opt/testharness/runs/$TAG/output
echo witness
cat "$OUT/witness.json" 2>/dev/null | grep -E 'pid|tohost_addr|elfSha256' | head -12
PID=$(python3 - <<'PY' 2>/dev/null || true
import json
print(json.load(open('/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r2-800/output/witness.json'))['pid'])
PY
)
echo pid=$PID
if [ -n "$PID" ] && [ -d /proc/$PID ]; then taskset -pc 2,8 "$PID" 2>/dev/null || true; fi
grep -E 'tohost_addr|rvf_tracer' "$OUT/run-hyp8.log" 2>/dev/null | head -5
echo automation-update
python3 - <<'PY'
from pathlib import Path
tag='hyp8-bootwitness-camref-openwrtinitblj12r2-800'
old='hyp8-bootwitness-camref-openwrtinitblj12r-800'
for fn in ['/tmp/auto-ingest-active.sh','/tmp/bootwatch_active.py']:
 p=Path(fn)
 if not p.exists(): continue
 s=p.read_text()
 if tag in s:
  print(fn,'already');continue
 if old in s:
  if fn.endswith('.py'):
   s=s.replace('"'+old+'"','"'+old+'", "'+tag+'"').replace("'"+old+"'","'"+old+"', '"+tag+"'")
  else:
   s=s.replace(old,old+' '+tag)
  p.write_text(s);print(fn,'updated')
 else: print(fn,'anchor-missing')
PY
for p in $(pgrep -f '^python3 /tmp/bootwatch_active.py$' || true); do kill $p; done
for p in $(pgrep -f '^bash /tmp/auto-ingest-active.sh$' || true); do kill $p; done
sleep 1
nohup bash /tmp/auto-ingest-active.sh >/tmp/auto-ingest-active.out 2>&1 < /dev/null & echo ingest=$!
nohup python3 /tmp/bootwatch_active.py >/tmp/bootwatch_active.out 2>&1 < /dev/null & echo bootwatch=$!
