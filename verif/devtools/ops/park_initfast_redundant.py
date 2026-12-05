import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
tag='hyp8-bootwitness-camref-openwrtinitfastsstc12-800'
r=th.Remote(th.HOST);r.start_master();p=r.run('python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force '+tag+' 2>&1|tail -2',capture=True,check=False,timeout=70);print(p.stdout)
remote='''
import json,os,signal
tag='hyp8-bootwitness-camref-openwrtinitfastsstc12-800'
try:
 w=json.load(open('/opt/testharness/runs/'+tag+'/output/witness.json'));pid=int(w.get('pid',0));print('pid',pid)
 if pid:os.kill(pid,signal.SIGTERM);print('parked')
except Exception as e:print('stop',repr(e))
'''
enc=base64.b64encode(remote.encode()).decode();print(r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15).stdout);r.close()
