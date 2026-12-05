set -eu
cat > /tmp/auto-ingest-active.sh <<'EOS'
#!/bin/bash
for i in $(seq 1 240); do
  for tag in hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-openwrtblshzmini64-500 hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt2500 hyp8-bootwitness-camref-storamicbopt2-2500 hyp8-bootwitness-camref-storamicbopt3-2500; do
    python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force "$tag" >/dev/null 2>&1
  done
  sleep 600
done
EOS
chmod +x /tmp/auto-ingest-active.sh
cat > /tmp/bootwatch_active.py <<'EOS'
#!/usr/bin/env python3
import re,time,traceback
from pathlib import Path
TAGS=['hyp8-bootwitness-camref-openwrtinitblj12-800','hyp8-bootwitness-camref-openwrtblshzmini64-500','hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-storamicbopt2500','hyp8-bootwitness-camref-storamicbopt2-2500','hyp8-bootwitness-camref-storamicbopt3-2500']
KEY=re.compile(r'(Memory:|SLUB:|clocksource|Switched to clocksource|initcall|initramfs|Freeing unused|Run /init|as init process|/bin/sh|Console is alive|procd|press Enter|can.t access tty|random: crng|Kernel panic|Oops|BUG:|%Error|assert)',re.I)
CKPT=re.compile(r'STORAMIC_CKPT_STATE')
last={t:0 for t in TAGS};seen={t:set() for t in TAGS}
out=open('/opt/testharness/runs/bootwatch-active.log','a',buffering=1)
print(time.strftime('%F %T'),'ACTIVE_WATCH_START_STORAMIC',file=out)
while True:
    try:
        for tag in TAGS:
            od=Path('/opt/testharness/runs')/tag/'output'
            cyc=0
            lp=od/'run-hyp8.log'
            lines=[]
            if lp.is_file():
                lines=lp.read_text(errors='replace').splitlines()[-800:]
                for ln in reversed(lines):
                    m=re.search(r'\bcyc=(\d+)',ln)
                    if m: cyc=int(m.group(1));break
                for ln in lines:
                    if CKPT.search(ln) and ln not in seen[tag]:
                        seen[tag].add(ln);print(time.strftime('%F %T'),tag,'CKPT',f'cyc={cyc}',ln,file=out)
            up=od/'uart.txt'
            if up.is_file():
                for ln in up.read_text(errors='replace').splitlines():
                    if KEY.search(ln) and ln not in seen[tag]:
                        seen[tag].add(ln);print(time.strftime('%F %T'),tag,'MILESTONE',f'cyc={cyc}',ln,file=out)
            if cyc//10000000>last[tag]:
                last[tag]=cyc//10000000
                print(time.strftime('%F %T'),tag,'CYC',cyc,file=out)
    except Exception:
        traceback.print_exc(file=out)
    time.sleep(180)
EOS
cat > /tmp/autostop-canonical.py <<'EOS'
#!/usr/bin/env python3
import json,os,re,signal,subprocess,time,traceback
from pathlib import Path
TAGS=['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-storamicbopt2500','hyp8-bootwitness-camref-storamicbopt2-2500','hyp8-bootwitness-camref-storamicbopt3-2500']
pos=re.compile(r'Please press Enter to activate this console|can.t access tty|/bin/sh:.*job control',re.I)
bad=re.compile(r'Kernel panic|Oops|BUG:|%Error',re.I)
out=open('/opt/testharness/runs/autostop-canonical.log','a',buffering=1)
print(time.strftime('%F %T'),'CANONICAL_WATCH_START_STORAMIC',file=out)
done=set()
while True:
 try:
  for tag in TAGS:
   if tag in done: continue
   up=Path('/opt/testharness/runs')/tag/'output/uart.txt'
   if not up.is_file(): continue
   text=up.read_text(errors='replace')[-300000:]
   m=pos.search(text);b=bad.search(text)
   if m or b:
    kind='POSITIVE' if m else 'ERROR';match=(m or b).group(0)
    print(time.strftime('%F %T'),tag,kind,repr(match),file=out)
    subprocess.run(['python3','/opt/testharness/tracedb/ingest.py','--db','/opt/testharness/tracedb/hyp8-trace.sqlite','--force',tag],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=180)
    try:
     w=json.load(open('/opt/testharness/runs/'+tag+'/output/witness.json'));pid=int(w.get('pid',0))
     if pid:os.kill(pid,signal.SIGTERM);print(time.strftime('%F %T'),tag,'STOPPED',pid,file=out)
    except Exception as e:print(time.strftime('%F %T'),tag,'STOP_ERROR',repr(e),file=out)
    done.add(tag)
 except Exception:
  traceback.print_exc(file=out)
 if len(done)==len(TAGS):
  print(time.strftime('%F %T'),'CANONICAL_WATCH_DONE',file=out);break
 time.sleep(180)
EOS
# Replace only the lightweight automation processes, never simulation witnesses.
pkill -f '^bash /tmp/auto-ingest-active.sh' 2>/dev/null || true
pkill -f '^python3 /tmp/bootwatch_active.py' 2>/dev/null || true
pkill -f '^python3 /tmp/autostop-canonical.py' 2>/dev/null || true
sleep 1
nohup bash /tmp/auto-ingest-active.sh >/dev/null 2>&1 < /dev/null &
nohup python3 /tmp/bootwatch_active.py >/dev/null 2>&1 < /dev/null &
nohup python3 /tmp/autostop-canonical.py >/dev/null 2>&1 < /dev/null &
echo restarted
ps auxww | grep -E '/tmp/(auto-ingest-active|bootwatch_active|autostop-canonical)' | grep -v grep
