import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
newtags=['hyp8-bootwitness-camref-openwrtblshzsstc12-500','hyp8-bootwitness-camref-openwrtinitxsstc12-800']
remote='''
import os,signal,subprocess,time
from pathlib import Path
newtags=TAGSREP
wp=Path('/tmp/bootwatch_active.py');s=wp.read_text()
for new in newtags:
 if new not in s:s=s.replace("'hyp8-bootwitness-camref-canonical2500r'","'"+new+"','hyp8-bootwitness-camref-canonical2500r'")
wp.write_text(s)
ip=Path('/tmp/auto-ingest-active.sh');s=ip.read_text()
for new in newtags:
 if new not in s:s=s.replace('hyp8-bootwitness-camref-canonical2500r',new+' hyp8-bootwitness-camref-canonical2500r')
ip.write_text(s)
ap=Path('/tmp/autostop-diag.py');s=ap.read_text()
if newtags[0] not in s:
 anchor=" 'hyp8-bootwitness-camref-openwrtblshzfast500': re.compile"
 ins=" '"+newtags[0]+"': re.compile('can.t access tty|/bin/sh:.*job control',re.I),"+chr(10)+anchor
 s=s.replace(anchor,ins,1)
if newtags[1] not in s:
 anchor=" 'hyp8-bootwitness-camref-openwrtinitzfast800': re.compile"
 ins=" '"+newtags[1]+"': re.compile('Please press Enter to activate this console',re.I),"+chr(10)+anchor
 s=s.replace(anchor,ins,1)
ap.write_text(s)
print('included',all(x in wp.read_text() and x in ip.read_text() and x in ap.read_text() for x in newtags))
for line in subprocess.run(['ps','-eo','pid,args'],capture_output=True,text=True).stdout.splitlines():
 if any(x in line for x in ['/tmp/bootwatch_active.py','/tmp/auto-ingest-active.sh','/tmp/autostop-diag.py']) and 'grep' not in line:
  try:os.kill(int(line.strip().split(None,1)[0]),signal.SIGTERM)
  except Exception:pass
time.sleep(1)
for cmd in [['/bin/bash','/tmp/auto-ingest-active.sh'],['python3','/tmp/bootwatch_active.py'],['python3','/tmp/autostop-diag.py']]:
 out=open('/tmp/'+cmd[-1].split('/')[-1]+'.nohup','ab');q=subprocess.Popen(cmd,stdout=out,stderr=out,stdin=subprocess.DEVNULL,start_new_session=True);print(cmd[-1],q.pid)
'''.replace('TAGSREP',repr(newtags))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
