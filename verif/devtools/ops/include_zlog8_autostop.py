import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
new='hyp8-bootwitness-camref-openwrtinitzlog8-800'
remote='''
import subprocess,os,signal,time
from pathlib import Path
new=NEWREP
p=Path('/tmp/autostop-diag.py');s=p.read_text()
if new not in s:
 anchor=" 'hyp8-bootwitness-camref-openwrtinitzfast800': re.compile"
 ins=" '"+new+"': re.compile(r'Please press Enter to activate this console',re.I),"+chr(10)+anchor
 p.write_text(s.replace(anchor,ins,1))
print('has',new in p.read_text())
for line in subprocess.run(['ps','-eo','pid,args'],capture_output=True,text=True).stdout.splitlines():
 if '/tmp/autostop-diag.py' in line and 'grep' not in line:
  try: os.kill(int(line.strip().split(None,1)[0]),signal.SIGTERM)
  except Exception: pass
time.sleep(1)
out=open('/tmp/autostop-diag.nohup','ab');q=subprocess.Popen(['python3','/tmp/autostop-diag.py'],stdout=out,stderr=out,stdin=subprocess.DEVNULL,start_new_session=True);print('pid',q.pid)
'''.replace('NEWREP',repr(new))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
