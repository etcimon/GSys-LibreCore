import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import subprocess,os,signal,time
from pathlib import Path
p=Path('/tmp/autostop-diag.py');s=p.read_text()
s=s.replace(" re.compile(r'Please press Enter to activate this console|Console is alive',re.I)"," re.compile(r'Please press Enter to activate this console',re.I)")
p.write_text(s)
print('tightened','Console is alive' not in s)
for line in subprocess.run(['ps','-eo','pid,args'],capture_output=True,text=True).stdout.splitlines():
 if '/tmp/autostop-diag.py' in line and 'grep' not in line:
  try: pid=int(line.strip().split(None,1)[0]);os.kill(pid,signal.SIGTERM);print('stopped',pid)
  except Exception as e: print('stoperr',repr(e))
time.sleep(1)
out=open('/tmp/autostop-diag.nohup','ab');q=subprocess.Popen(['python3','/tmp/autostop-diag.py'],stdout=out,stderr=out,stdin=subprocess.DEVNULL,start_new_session=True);print('newpid',q.pid)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
