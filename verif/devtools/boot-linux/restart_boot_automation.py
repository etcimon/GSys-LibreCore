import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import subprocess,os,signal,time
for line in subprocess.run(['ps','-eo','pid,args'],capture_output=True,text=True).stdout.splitlines():
 if any(x in line for x in ['/tmp/bootwatch_active.py','/tmp/auto-ingest-active.sh','/tmp/autostop-diag.py']) and 'grep' not in line:
  try: os.kill(int(line.strip().split(None,1)[0]),signal.SIGTERM)
  except Exception: pass
time.sleep(1)
for cmd in [['/bin/bash','/tmp/auto-ingest-active.sh'],['python3','/tmp/bootwatch_active.py'],['python3','/tmp/autostop-diag.py']]:
 out=open('/tmp/'+cmd[-1].split('/')[-1]+'.nohup','ab');q=subprocess.Popen(cmd,stdout=out,stderr=out,stdin=subprocess.DEVNULL,start_new_session=True);print(cmd[-1],q.pid)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
