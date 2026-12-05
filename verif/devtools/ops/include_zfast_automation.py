import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
new='hyp8-bootwitness-camref-openwrtblshzfast500'
remote='''
import os,signal,subprocess,time
from pathlib import Path
new=NEWREP
for fn in ['/tmp/bootwatch_active.py','/tmp/auto-ingest-active.sh']:
 p=Path(fn);s=p.read_text()
 if new not in s:
  s=s.replace('hyp8-bootwitness-camref-canonical2500r',new+' hyp8-bootwitness-camref-canonical2500r') if fn.endswith('.sh') else s.replace("'hyp8-bootwitness-camref-canonical2500r'","'"+new+"','hyp8-bootwitness-camref-canonical2500r'")
  p.write_text(s)
 print(fn,new in s)
p=Path('/tmp/autostop-diag.py');s=p.read_text()
if new not in s:
 ins=" '"+new+"': re.compile(r\\\"can't access tty|/bin/sh:.*job control\\\",re.I),"+chr(10)+" 'hyp8-bootwitness-camref-openwrtblshzrone500': re.compile"
 s=s.replace(" 'hyp8-bootwitness-camref-openwrtblshzrone500': re.compile",ins,1)
 p.write_text(s)
print('autostop',new in s)
for line in subprocess.run(['ps','-eo','pid,args'],capture_output=True,text=True).stdout.splitlines():
 if ('/tmp/bootwatch_active.py' in line or '/tmp/auto-ingest-active.sh' in line or '/tmp/autostop-diag.py' in line) and 'grep' not in line:
  try: os.kill(int(line.strip().split(None,1)[0]),signal.SIGTERM)
  except Exception: pass
time.sleep(1)
for cmd in [['/bin/bash','/tmp/auto-ingest-active.sh'],['python3','/tmp/bootwatch_active.py'],['python3','/tmp/autostop-diag.py']]:
 out=open('/tmp/'+cmd[-1].split('/')[-1]+'.nohup','ab');q=subprocess.Popen(cmd,stdout=out,stderr=out,stdin=subprocess.DEVNULL,start_new_session=True);print('pid',q.pid,cmd[-1])
'''.replace('NEWREP',repr(new))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
