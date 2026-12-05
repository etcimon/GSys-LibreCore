cat > /opt/testharness/runs/watch-storamic-flow.py <<'PY'
#!/usr/bin/env python3
import subprocess,time
from pathlib import Path
tag='hyp8-storamic-scalar-bopt-flow'
res=Path('/opt/testharness/runs')/tag/'output'/'storamic-ckpt-results.json'
log=Path('/opt/testharness/runs/watch-storamic-flow.log')
def note(s):
 with log.open('a') as f: f.write(time.strftime('%F %T')+' '+s+'\n')
note('watch start')
seen=False
for _ in range(48):
 if res.is_file() and res.stat().st_size:
  subprocess.run(['python3','/opt/testharness/tracedb/ingest.py','--db','/opt/testharness/tracedb/hyp8-trace.sqlite','--force',tag],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=300)
  note('ingested final results')
  seen=True
  break
 time.sleep(300)
if not seen: note('deadline without final results')
PY
chmod +x /opt/testharness/runs/watch-storamic-flow.py
if ! pgrep -f watch-storamic-flow.py >/dev/null 2>&1; then nohup python3 /opt/testharness/runs/watch-storamic-flow.py >/dev/null 2>&1 < /dev/null & echo $!; else pgrep -f watch-storamic-flow.py | head -1; fi
