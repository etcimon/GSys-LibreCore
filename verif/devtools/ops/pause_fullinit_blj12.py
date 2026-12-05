import sys,base64
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
tag='hyp8-bootwitness-camref-openwrtinitblj12-800'
p=r.run(f'python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force {tag} 2>&1 | tail -4',capture=True,check=False,timeout=40);print(p.stdout)
code='''import json,os,signal
tag="hyp8-bootwitness-camref-openwrtinitblj12-800"
w=json.load(open("/opt/testharness/runs/"+tag+"/output/witness.json"));pid=int(w.get("pid",0));print("pausing",tag,pid)
if pid: os.kill(pid,signal.SIGTERM)
'''
enc=base64.b64encode(code.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout)
# remove it from active automation while paused, leaving scripts easy to re-add later
code2='''from pathlib import Path
old="hyp8-bootwitness-camref-openwrtinitblj12-800"
for fn in ["/tmp/bootwatch_active.py","/tmp/auto-ingest-active.sh","/tmp/autostop-diag.py"]:
 p=Path(fn);s=p.read_text();s=s.replace("'"+old+"',","").replace(old+" ","").replace(" '"+old+"': re.compile(r'Please press Enter to activate this console',re.I),\n","")
 p.write_text(s);print(fn,'old_present',old in s)
'''
enc=base64.b64encode(code2.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout)
r.close()
