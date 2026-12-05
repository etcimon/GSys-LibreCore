import sys,base64
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
old='hyp8-bootwitness-camref-openwrtinitrngsstc12-800'
new='hyp8-bootwitness-camref-openwrtinitrngfix12-800'
code='''from pathlib import Path
old=OLD;new=NEW
for fn in ["/tmp/bootwatch_active.py","/tmp/auto-ingest-active.sh","/tmp/autostop-diag.py"]:
 p=Path(fn);s=p.read_text();s=s.replace(old+",","").replace(old+" ","").replace("'"+old+"',","").replace("'"+old+"'","")
 p.write_text(s);print(fn,"new",new in s,"old",old in s)
'''.replace('OLD',repr(old)).replace('NEW',repr(new))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(code.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
