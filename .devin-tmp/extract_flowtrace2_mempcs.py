import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r'''python3 - <<'PY2'
import re
p='/opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace2/output/run-hyp8.log'
lo=27461000; hi=27480000
pcs={'ffffffff808000f6':'lw16','ffffffff8080010a':'ld0','ffffffff80800118':'ld8','ffffffff80800112':'jalr','ffffffff8002e8f4':'parameq','ffffffff80800142':'scanaddi'}
print('MEMPC_SCAN')
with open(p,errors='replace') as f:
 for line in f:
  if '[smt-flow]' not in line: continue
  if not any(x in line for x in pcs): continue
  m=re.search(r'cycle=(\d+)',line)
  c=int(m.group(1)) if m else -1
  if '[smt-flow] operands' in line:
   m=re.search(r'time=(\d+)',line); c=(int(m.group(1))-20) if m else -1
  if c<lo or c>hi: continue
  if (' wb ' in line or ' alloc ' in line or ' operands ' in line or ' retire ' in line): print(line.rstrip()[:420])
PY2'''
 p=r.run(cmd,check=False,capture=True,timeout=180)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
