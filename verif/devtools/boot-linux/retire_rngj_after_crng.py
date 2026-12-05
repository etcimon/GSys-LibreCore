import sys,base64
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
tag='hyp8-bootwitness-camref-openwrtinitrngj12-800'
r=th.Remote(th.HOST);r.start_master()
p=r.run('python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force '+tag+' 2>&1 | tail -3',capture=True,check=False,timeout=90);print(p.stdout)
remote='''
import json,os,signal
p='/opt/testharness/runs/TAG/output/witness.json'
w=json.load(open(p));pid=int(w.get('pid',0));print('pid',pid)
if pid: os.kill(pid,signal.SIGTERM);print('stopped')
'''.replace('TAG',tag)
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
