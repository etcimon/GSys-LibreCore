import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
new='hyp8-bootwitness-camref-openwrtinitzfast800'
remote='''
import os,signal,subprocess,time
from pathlib import Path
new=NEWREP
wp=Path('/tmp/bootwatch_active.py');s=wp.read_text()
if new not in s: wp.write_text(s.replace("'hyp8-bootwitness-camref-canonical2500r'","'"+new+"','hyp8-bootwitness-camref-canonical2500r'"))
ip=Path('/tmp/auto-ingest-active.sh');s=ip.read_text()
if new not in s: ip.write_text(s.replace('hyp8-bootwitness-camref-canonical2500r',new+' hyp8-bootwitness-camref-canonical2500r'))
ap=Path('/tmp/autostop-diag.py');s=ap.read_text()
if new not in s:
 anchor=" 'hyp8-bootwitness-camref-openwrtinitzrone800': re.compile"
 ins=" '"+new+"': re.compile(r'Please press Enter to activate this console',re.I),"+chr(10)+anchor
 ap.write_text(s.replace(anchor,ins,1))
print('included',new in wp.read_text(),new in ip.read_text(),new in ap.read_text())
for line in subprocess.run(['ps','-eo','pid,args'],capture_output=True,text=True).stdout.splitlines():
 if ('/tmp/bootwatch_active.py' in line or '/tmp/auto-ingest-active.sh' in line or '/tmp/autostop-diag.py' in line) and 'grep' not in line:
  try: os.kill(int(line.strip().split(None,1)[0]),signal.SIGTERM)
  except Exception: pass
time.sleep(1)
for cmd in [['/bin/bash','/tmp/auto-ingest-active.sh'],['python3','/tmp/bootwatch_active.py'],['python3','/tmp/autostop-diag.py']]:
 out=open('/tmp/'+cmd[-1].split('/')[-1]+'.nohup','ab');q=subprocess.Popen(cmd,stdout=out,stderr=out,stdin=subprocess.DEVNULL,start_new_session=True);print('pid',q.pid)
'''.replace('NEWREP',repr(new))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
