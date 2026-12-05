import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd='cat /opt/testharness/runs/hyp8-bootwitness-iqkill-fasttime/output/witness.json 2>/dev/null; echo LOG; ls -l /opt/testharness/runs/hyp8-bootwitness-iqkill-fasttime/output/run-hyp8.log 2>/dev/null; tail -20 /opt/testharness/runs/hyp8-bootwitness-iqkill-fasttime/output/run-hyp8.log 2>/dev/null; echo PS; ps -eo pid,stat,etime,cmd | grep fasttime -C0 | grep -v grep; ps -eo pid,stat,etime,cmd | grep Variane_testharness | grep -v grep'
p=r.run(cmd,check=False,capture=True,timeout=25)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
