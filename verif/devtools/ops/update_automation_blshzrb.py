import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
new='hyp8-bootwitness-camref-openwrtblshzrb500'
remote='''
import os,signal,subprocess,time
from pathlib import Path
new=NEWREP
wp=Path('/tmp/bootwatch_active.py');s=wp.read_text()
if new not in s:
 s=s.replace("'hyp8-bootwitness-camref-openwrtblsh1ms500'","'hyp8-bootwitness-camref-openwrtblsh1ms500','"+new+"'")
 if new not in s: s=s.replace("'hyp8-bootwitness-camref-canonical2500r'","'"+new+"','hyp8-bootwitness-camref-canonical2500r'")
 wp.write_text(s)
ip=Path('/tmp/auto-ingest-active.sh');s=ip.read_text()
if new not in s:
 s=s.replace('hyp8-bootwitness-camref-openwrtblsh1ms500 ','hyp8-bootwitness-camref-openwrtblsh1ms500 '+new+' ')
 if new not in s: s=s.replace('hyp8-bootwitness-camref-canonical2500r',new+' hyp8-bootwitness-camref-canonical2500r')
 ip.write_text(s)
print('has',new in wp.read_text(),new in ip.read_text())
for line in subprocess.run(['ps','-eo','pid,args'],capture_output=True,text=True).stdout.splitlines():
 if ('/tmp/bootwatch_active.py' in line or '/tmp/auto-ingest-active.sh' in line) and 'grep' not in line:
  try: pid=int(line.strip().split(None,1)[0]);os.kill(pid,signal.SIGTERM);print('stopped',pid)
  except Exception as e: print('stoperr',repr(e))
time.sleep(1)
out1=open('/tmp/auto-ingest-active.log','ab');out2=open('/tmp/bootwatch_active.nohup','ab')
p1=subprocess.Popen(['/bin/bash','/tmp/auto-ingest-active.sh'],stdout=out1,stderr=out1,stdin=subprocess.DEVNULL,start_new_session=True)
p2=subprocess.Popen(['python3','/tmp/bootwatch_active.py'],stdout=out2,stderr=out2,stdin=subprocess.DEVNULL,start_new_session=True)
print('newpids',p1.pid,p2.pid)
'''.replace('NEWREP',repr(new))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);print(p.stderr[-300:]);r.close()
