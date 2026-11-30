import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import json,os,signal
p='/opt/testharness/runs/hyp8-bootwitness-iqkill-openwrt-norand64/output/witness.json'
try:
 w=json.load(open(p)); pid=int(w.get('pid',0)); print('pid',pid)
 if pid: os.kill(pid,signal.SIGTERM); print('sent SIGTERM')
except Exception as e: print('stop error',repr(e))
'''
enc=base64.b64encode(remote.encode()).decode()
p=r.run('echo '+enc+' | base64 -d | python3; sleep 1; pgrep -af hyp8-bootwitness-iqkill-openwrt-norand64 | head -3 || true',capture=True,check=False,timeout=20)
print(p.stdout);print(p.stderr[-300:]);r.close()
