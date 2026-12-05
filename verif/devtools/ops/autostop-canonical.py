#!/usr/bin/env python3
import json,os,re,signal,subprocess,time,traceback
from pathlib import Path
TAGS=['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-storamicbopt2500','hyp8-bootwitness-camref-storamicbopt2-2500', 'hyp8-bootwitness-camref-storamicbopt5-2500','hyp8-bootwitness-camref-storamicbopt4-2500','hyp8-bootwitness-camref-openwrtinitblj12r2-800', 'hyp8-bootwitness-camref-openwrtinitxrd64-800', 'hyp8-bootwitness-camref-openwrtinitxrdl7-800', 'hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800', 'hyp8-bootwitness-camref-openwrtblshzmini64-500','hyp8-bootwitness-camref-stqloopfixmini64-200','hyp8-bootwitness-camref-stqloopfix2mini64-200']
pos=re.compile(r'Please press Enter to activate this console|can.t access tty|/bin/sh:.*job control|procd:',re.I)
bad=re.compile(r'Kernel panic|Oops|BUG:|%Error|Active region did not converge',re.I)
out=open('/opt/testharness/runs/autostop-canonical.log','a',buffering=1)
print(time.strftime('%F %T'),'CANONICAL_WATCH_START_STORAMIC',file=out)
done=set()
while True:
 try:
  for tag in TAGS:
   if tag in done: continue
   od=Path('/opt/testharness/runs')/tag/'output'
   up=od/'uart.txt'
   if not up.is_file(): continue
   text=up.read_text(errors='replace')[-300000:]
   rp=od/'run-hyp8.log'
   rtext=rp.read_text(errors='replace')[-300000:] if rp.is_file() else ''
   m=pos.search(text);b=bad.search(text) or bad.search(rtext)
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
