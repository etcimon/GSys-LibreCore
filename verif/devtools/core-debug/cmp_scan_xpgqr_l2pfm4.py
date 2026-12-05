import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote_py = '''import re
pairs=[("xpgqr","/opt/testharness/runs/mc-directed-l3pf4xpgqr-t1/output/mc_l3_stride_scan.log"),("l2pfm4","/opt/testharness/runs/mc-directed-l2pfm4-t1/output/mc_l3_stride_scan.log")]
for tag,path in pairs:
 print(tag)
 try:t=open(path,errors="replace").read().splitlines()
 except FileNotFoundError: print("missing"); continue
 for x in t:
  if "[cycprog]" in x and "gen_core[0]" in x and " hart=0 " in x:
   m=re.search(r"cyc=(\d+).*retired=(\d+)",x)
   if m: print(m.group(1),m.group(2))
'''
cmd="python3 - <<'PY2'\n"+remote_py+"\nPY2"
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print(p.stderr,file=sys.stderr)
r.close()
