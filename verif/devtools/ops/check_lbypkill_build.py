import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="ps auxww | grep -E 'hyp8-integ-poshead-lbypkill|run_hyp8_integration|verilator' | grep -v grep | head -20; echo FILES; find /opt/testharness/runs/hyp8-integ-poshead-lbypkill -maxdepth 3 -type f -printf '%TY-%Tm-%Td %TH:%TM %s %p\n' 2>/dev/null | sort | tail -20; echo OUTLOGS; for f in /opt/testharness/runs/hyp8-integ-poshead-lbypkill/output/*; do echo ===$f; tail -20 \"$f\" 2>/dev/null; done"
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-10000:])
 if p.stderr: print('ERR',p.stderr[-1000:])
finally:r.close()
