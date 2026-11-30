import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r'''python3 - <<'RP'
import re
src='/opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace3/output/run-hyp8.log'
out='/opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace3/output/origin_window.raw'
lo=29822970; hi=29823140
pat=re.compile(r'(?:cycle=| c=)(\d+)')
keep=('smt-flow','disp','ldst','ldfsm','ldport','lsqb','win')
with open(src,errors='replace') as f, open(out,'w') as o:
 for line in f:
  if not any(k in line for k in keep): continue
  m=pat.search(line)
  if m and lo<=int(m.group(1))<=hi: o.write(line)
print(out)
RP
wc -l /opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace3/output/origin_window.raw'''
 p=r.run(cmd,check=False,capture=True,timeout=210)
 print(p.stdout[-1000:])
 if p.stderr: print('STDERR',p.stderr[-400:])
finally:r.close()
