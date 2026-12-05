import sys,base64
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
old='hyp8-bootwitness-camref-openwrtinitblj12-800'
script=r'''#!/usr/bin/env python3
import json,os,re,signal,subprocess,time,traceback
from pathlib import Path
SPECS={
 'hyp8-bootwitness-camref-openwrtblshj12-500': re.compile(r"can't access tty|/bin/sh:.*job control|^# ",re.I|re.M),
 'hyp8-bootwitness-camref-openwrtinitrngj12-800': re.compile(r'Please press Enter to activate this console',re.I),
}
out=open('/opt/testharness/runs/autostop-diag.log','a',buffering=1)
print(time.strftime('%F %T'),'AUTOSTOP_START_BLJ_PAUSED',file=out)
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
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(script.encode()).decode()
# write clean autostop and remove paused tag from simple watcher/ingest lists
code="""from pathlib import Path
old=OLDREP
wp=Path('/tmp/bootwatch_active.py');s=wp.read_text();s=s.replace(chr(39)+old+chr(39)+',','');wp.write_text(s);print('bootwatch_old',old in s)
ip=Path('/tmp/auto-ingest-active.sh');s=ip.read_text();s=s.replace(old+' ','');ip.write_text(s);print('ingest_old',old in s)
""".replace('OLDREP',repr(old))
enc2=base64.b64encode(code.encode()).decode()
cmd='echo '+enc+'|base64 -d >/tmp/autostop-diag.py; chmod +x /tmp/autostop-diag.py; python3 -m py_compile /tmp/autostop-diag.py && echo AUTOSTOP_VALID; echo '+enc2+'|base64 -d|python3'
p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout)
# restart autostop only
restart='''import os,signal,subprocess,time
for line in subprocess.run(['ps','-eo','pid,args'],capture_output=True,text=True).stdout.splitlines():
 if '/tmp/autostop-diag.py' in line and 'grep' not in line:
  try:os.kill(int(line.strip().split(None,1)[0]),signal.SIGTERM)
  except Exception:pass
time.sleep(1)
out=open('/tmp/autostop-diag.py.nohup','ab');q=subprocess.Popen(['python3','/tmp/autostop-diag.py'],stdout=out,stderr=out,stdin=subprocess.DEVNULL,start_new_session=True);print('autostop',q.pid)
'''
enc3=base64.b64encode(restart.encode()).decode();p=r.run('echo '+enc3+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout)
r.close()
