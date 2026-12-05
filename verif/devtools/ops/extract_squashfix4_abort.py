import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=r"""python3 - <<'PY2'
path='/opt/testharness/runs/hyp8-bootwitness-squashfix4-1cpu/output/run-hyp8.log'
lines=open(path,errors='replace').readlines()
for i,l in enumerate(lines):
 if 'g6lc_iq_legal.sv:501' in l or 'Error-' in l or 'Assertion' in l or '$stop' in l:
  print('--- hit line',i+1,'---')
  print(''.join(lines[max(0,i-35):min(len(lines),i+20)]))
print('last120')
print(''.join(lines[-120:]))
PY2"""
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-12000:])
 if p.stderr: print('STDERR',p.stderr[-400:])
finally:r.close()
