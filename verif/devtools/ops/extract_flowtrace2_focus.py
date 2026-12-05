import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r'''python3 - <<'PY2'
import re
p='/opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace2/output/run-hyp8.log'
lo=27461000; hi=27480000
patterns=['[smt-flow] wb','[smt-flow] retire','[smt-flow] alloc','[smt-flow] control','[smt-flow] operands','[disp] alloc','[disp] wbclr','[disp] kill']
pc='ffffffff80800142'
print('FOCUS_SCAN')
with open(p,errors='replace') as f:
 for line in f:
  if not any(x in line for x in patterns): continue
  m=re.search(r'cycle=(\d+)',line)
  c=int(m.group(1)) if m else -1
  if '[disp]' in line:
   m=re.search(r'\[disp\] \w+ c=(\d+)',line); c=int(m.group(1)) if m else -1
  if '[smt-flow] operands' in line:
   m=re.search(r'time=(\d+)',line); c=(int(m.group(1))-20) if m else -1
  if c<lo or c>hi: continue
  # focus: scan addi pc, ids 6/19/26 in this interval, controls, or phys 2/18 events
  hit=(pc in line or 'id=6 gen=244741' in line or 'tid=6' in line or 'id=19 gen=240843' in line or 'id=26 gen=236835' in line or '[smt-flow] control' in line)
  if '[disp]' in line and re.search(r'(prd=2|prd=18|prs1=18|prs1=2)',line): hit=True
  if hit: print(line.rstrip()[:500])
PY2'''
 p=r.run(cmd,check=False,capture=True,timeout=180)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
