import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="python3 - <<'PY2'\np='/opt/testharness/runs/hyp8-bootwitness-iqkill-flowtrace/output/run-hyp8.log'\nimport os\nsz=os.path.getsize(p)\nwith open(p,'rb') as f:\n f.seek(max(0,sz-20000)); b=f.read()\nprint(b.decode(errors='replace')[-12000:])\nPY2"
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
