XRDTAG=hyp8-bootwitness-camref-openwrtinitxrd64-800
R2TAG=hyp8-bootwitness-camref-openwrtinitblj12r2-800
XPID=$(python3 - <<'PY' 2>/dev/null || true
import json
print(json.load(open('/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrd64-800/output/witness.json'))['pid'])
PY
)
R2PID=$(python3 - <<'PY' 2>/dev/null || true
import json
print(json.load(open('/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r2-800/output/witness.json'))['pid'])
PY
)
echo xpid=$XPID r2pid=$R2PID
# Pause the superseded compressed-initramfs diagnostic; it remains resumable if xrd proves incorrect.
if [ -n "$R2PID" ] && [ -d /proc/$R2PID ]; then kill -STOP "$R2PID" 2>/dev/null || true; fi
if [ -n "$XPID" ] && [ -d /proc/$XPID ]; then taskset -pc 2,5 "$XPID" 2>/dev/null || true; fi
echo states
ps -o pid,stat,psr,%cpu,etime,args -p $R2PID,$XPID 2>/dev/null
echo xrdhead
grep -a -E 'tohost_addr|preload|Kernel panic|%Error' /opt/testharness/runs/$XRDTAG/output/run-hyp8.log 2>/dev/null | head -8
python3 - <<'PY'
from pathlib import Path
new='hyp8-bootwitness-camref-openwrtinitxrd64-800'
for fn in ['/tmp/auto-ingest-active.sh','/tmp/bootwatch_active.py','/tmp/autostop-canonical.py']:
 p=Path(fn)
 if not p.exists():continue
 s=p.read_text()
 if new in s:print(fn,'already');continue
 anchor='hyp8-bootwitness-camref-openwrtinitblj12r2-800'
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
