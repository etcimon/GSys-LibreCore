import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="echo PROC; ps -eo pid,etime,args | grep -E 'hyp8-integ-poshead-squashfix3|Variane_testharness' | grep -v grep | head -10; echo LOGTAIL; tail -40 /opt/testharness/runs/hyp8-integ-poshead-squashfix3/output/model/build.log 2>/dev/null; echo FILES; ls -lh /opt/testharness/runs/hyp8-integ-poshead-squashfix3/output/model/Variane_testharness /opt/testharness/runs/hyp8-integ-poshead-squashfix3/output/results.json 2>&1"
 p=r.run(cmd,check=False,capture=True,timeout=20)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
