import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
script=r'''#!/usr/bin/env python3
import json,os,re,signal,subprocess,time,traceback
from pathlib import Path
SPECS={
 'hyp8-bootwitness-camref-openwrtblshzrone500': re.compile(r"can't access tty|/bin/sh:.*job control|^# ",re.I),
 'hyp8-bootwitness-camref-openwrtinitzrone800': re.compile(r'Please press Enter to activate this console|Console is alive',re.I),
}
out=open('/opt/testharness/runs/autostop-diag.log','a',buffering=1)
print(time.strftime('%F %T'),'AUTOSTOP_START',file=out)
done=set()
while True:
 try:
  for tag,pat in SPECS.items():
   if tag in done: continue
   up=Path('/opt/testharness/runs')/tag/'output/uart.txt'
   if not up.is_file(): continue
   text=up.read_text(errors='replace')[-200000:]
   m=pat.search(text)
   if not m: continue
   print(time.strftime('%F %T'),tag,'MATCH',repr(m.group(0)),file=out)
   subprocess.run(['python3','/opt/testharness/tracedb/ingest.py','--db','/opt/testharness/tracedb/hyp8-trace.sqlite','--force',tag],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=120)
   try:
    w=json.load(open('/opt/testharness/runs/'+tag+'/output/witness.json'));pid=int(w.get('pid',0))
    if pid: os.kill(pid,signal.SIGTERM);print(time.strftime('%F %T'),tag,'STOPPED',pid,file=out)
   except Exception as e: print(time.strftime('%F %T'),tag,'STOP_ERROR',repr(e),file=out)
   done.add(tag)
 except Exception:
  traceback.print_exc(file=out)
 if len(done)==len(SPECS):
  print(time.strftime('%F %T'),'AUTOSTOP_DONE',file=out);break
 time.sleep(180)
'''
remote='''
import subprocess,os,signal,time
from pathlib import Path
script=SCRIPTREP
Path('/tmp/autostop-diag.py').write_text(script)
os.chmod('/tmp/autostop-diag.py',0o755)
for line in subprocess.run(['ps','-eo','pid,args'],capture_output=True,text=True).stdout.splitlines():
 if '/tmp/autostop-diag.py' in line and 'grep' not in line:
  try: os.kill(int(line.strip().split(None,1)[0]),signal.SIGTERM)
  except Exception: pass
out=open('/tmp/autostop-diag.nohup','ab')
p=subprocess.Popen(['python3','/tmp/autostop-diag.py'],stdout=out,stderr=out,stdin=subprocess.DEVNULL,start_new_session=True)
print('autostop pid',p.pid)
'''.replace('SCRIPTREP',repr(script))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
