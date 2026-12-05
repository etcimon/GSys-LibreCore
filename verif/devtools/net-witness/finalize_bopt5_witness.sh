TAG=hyp8-bootwitness-camref-storamicbopt5-2500
OUT=/opt/testharness/runs/$TAG/output
cat "$OUT/witness.json" 2>/dev/null | grep -E 'modelSha256|elfSha256|pid|tohost_addr' | head -12
PID=$(python3 - <<'PY' 2>/dev/null || true
import json
print(json.load(open('/opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/witness.json'))['pid'])
PY
)
echo pid=$PID
if [ -n "$PID" ] && [ -d /proc/$PID ]; then taskset -pc 3,4 "$PID" 2>/dev/null || true; fi
grep -E 'tohost_addr|preload|rvf_tracer' "$OUT/run-hyp8.log" 2>/dev/null | head -8
python3 - <<'PY'
from pathlib import Path
new='hyp8-bootwitness-camref-storamicbopt5-2500'
for fn in ['/tmp/auto-ingest-active.sh','/tmp/bootwatch_active.py','/tmp/autostop-canonical.py']:
 p=Path(fn)
 if not p.exists():continue
 s=p.read_text()
 if new in s:print(fn,'already');continue
 anchor='hyp8-bootwitness-camref-storamicbopt2-2500'
 if fn.endswith('.py'):
  s=s.replace('"'+anchor+'"','"'+anchor+'", "'+new+'"').replace("'"+anchor+"'","'"+anchor+"', '"+new+"'")
 else:s=s.replace(anchor,anchor+' '+new)
 p.write_text(s);print(fn,'updated')
PY
for p in $(pgrep -f '^python3 /tmp/bootwatch_active.py$' || true); do kill $p 2>/dev/null || true; done
for p in $(pgrep -f '^bash /tmp/auto-ingest-active.sh$' || true); do kill $p 2>/dev/null || true; done
for p in $(pgrep -f '^python3 /tmp/autostop-canonical.py$' || true); do kill $p 2>/dev/null || true; done
sleep 1
nohup bash /tmp/auto-ingest-active.sh >/tmp/auto-ingest-active.out 2>&1 < /dev/null & echo ingest=$!
nohup python3 /tmp/bootwatch_active.py >/tmp/bootwatch_active.out 2>&1 < /dev/null & echo bootwatch=$!
nohup python3 /tmp/autostop-canonical.py >/tmp/autostop-canonical.out 2>&1 < /dev/null & echo autostop=$!
