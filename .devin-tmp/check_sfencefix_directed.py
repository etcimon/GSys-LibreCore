import sys,json
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="echo FILES; ls -lh /opt/testharness/runs/mc-sfencefix-directed-t1/output 2>/dev/null | tail -25; echo SUMMARY; cat /opt/testharness/runs/mc-sfencefix-directed-t1/output/summary.txt 2>/dev/null; echo RESULTS; cat /opt/testharness/runs/mc-sfencefix-directed-t1/output/mc-directed-results.json 2>/dev/null | head -160; echo PS; ps -eo pid,etime,cmd | grep mc-sfencefix-directed | grep -v grep | tail -5"
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-9000:])
finally:r.close()
