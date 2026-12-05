import sys,base64
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
old='hyp8-bootwitness-camref-openwrtinitrngfix12-800';new='hyp8-bootwitness-camref-openwrtinitrngj12-800'
code='''import os,signal,subprocess,time
from pathlib import Path
old=OLD;new=NEW
for fn in ["/tmp/bootwatch_active.py","/tmp/auto-ingest-active.sh","/tmp/autostop-diag.py"]:
 p=Path(fn);s=p.read_text();s=s.replace(old,new) if old in s else s
 if new not in s:
  if fn.endswith('bootwatch_active.py'):s=s.replace("'hyp8-bootwitness-camref-canonical2500r'","'"+new+"','hyp8-bootwitness-camref-canonical2500r'")
  elif fn.endswith('auto-ingest-active.sh'):s=s.replace(' hyp8-bootwitness-camref-canonical2500r',' '+new+' hyp8-bootwitness-camref-canonical2500r',1)
  else:s=s.replace(" 'hyp8-bootwitness-camref-openwrtinitblj12-800': re.compile"," '"+new+"': re.compile(r'Please press Enter to activate this console',re.I),"+chr(10)+" 'hyp8-bootwitness-camref-openwrtinitblj12-800': re.compile",1)
 p.write_text(s);print(fn,'new',new in s,'old',old in s)
subprocess.run(['python3','-m','py_compile','/tmp/autostop-diag.py'],check=True)
for line in subprocess.run(['ps','-eo','pid,args'],capture_output=True,text=True).stdout.splitlines():
 if any(x in line for x in ['/tmp/bootwatch_active.py','/tmp/auto-ingest-active.sh','/tmp/autostop-diag.py']) and 'grep' not in line:
  try:os.kill(int(line.strip().split(None,1)[0]),signal.SIGTERM)
  except Exception:pass
time.sleep(1)
for cmd in [['/bin/bash','/tmp/auto-ingest-active.sh'],['python3','/tmp/bootwatch_active.py'],['python3','/tmp/autostop-diag.py']]:
 out=open('/tmp/'+cmd[-1].split('/')[-1]+'.nohup','ab');q=subprocess.Popen(cmd,stdout=out,stderr=out,stdin=subprocess.DEVNULL,start_new_session=True);print(cmd[-1],q.pid)
'''.replace('OLD',repr(old)).replace('NEW',repr(new))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(code.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
