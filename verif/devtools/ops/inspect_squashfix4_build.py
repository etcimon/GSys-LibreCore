import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="echo PROC; ps -eo pid,etime,pcpu,args | grep -E 'squashfix4|run_hyp8_integration' | grep -v grep | head -20; echo FILES; find /opt/testharness/runs/hyp8-integ-poshead-squashfix4/output -maxdepth 2 -type f -printf '%TY-%Tm-%Td %TH:%TM:%TS %s %p\n' 2>/dev/null | sort | tail -25; echo RUNLOG; tail -80 /opt/testharness/runs/hyp8-integ-poshead-squashfix4/run_hyp8_integration.log 2>/dev/null; echo OUTLOG; tail -80 /opt/testharness/runs/hyp8-integ-poshead-squashfix4/output/run_hyp8_integration.log 2>/dev/null"
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
