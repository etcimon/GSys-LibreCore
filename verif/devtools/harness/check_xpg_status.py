import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

remote_code = r'''
import re,pathlib,os
for tag,names in [("mc-directed-l3pf4xpg-t1",["mc_l2_write_read","mc_l3_stride_scan"]),("mc-directed-l3pf4xpgq-t1",["mc_l2_write_read","mc_l3_stride_scan"])]:
 print("TAG",tag)
 base=pathlib.Path("/opt/testharness/runs")/tag/"output"
 for name in names:
  p=base/(name+".log")
  if not p.exists(): print(name,"NOLOG"); continue
  t=p.read_text(errors="replace")
  c=[int(m.group(1)) for m in re.finditer(r"\[cycprog\].*cyc=(\d+)",t)]
  print(name,"maxcyc",max(c) if c else 0,"done",bool(re.search(r"SUCCESS|FAILED",t)))
  for line in t.splitlines():
   if "[mc_cache]" in line or "[mc_hub]" in line or "SUCCESS" in line or "FAILED" in line:
    print(line[-500:])
for wit in ["hyp8-witness-l3pf4xpgq","hyp8-witness-l3pf4xpgqr"]:
 print("WIT",wit,"bin",os.path.exists(f"/opt/testharness/runs/{wit}/output/model/Variane_testharness"))
'''

import base64
b64 = base64.b64encode(remote_code.encode()).decode()
r = th.Remote(th.HOST)
r.start_master()
try:
    cmd = "printf %s " + b64 + " | base64 -d > /tmp/check_xpg_status.py && python3 /tmp/check_xpg_status.py"
    p = r.run(cmd, check=False, capture=True, timeout=40)
    print(p.stdout)
    if p.stderr:
        print('STDERR', p.stderr)
finally:
    r.close()
