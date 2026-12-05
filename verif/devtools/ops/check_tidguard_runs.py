import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd = "echo PS; ps -eo pid,etime,cmd | grep -E 'tidguard|Variane' | grep -v grep | tail -30; echo WIT; ls -lh /opt/testharness/runs/hyp8-bootwitness-tidguard-1cpu/output 2>/dev/null; tail -12 /opt/testharness/runs/hyp8-bootwitness-tidguard-1cpu/output/run-hyp8.log 2>/dev/null; echo DIR; ls -lh /opt/testharness/runs/mc-tidguard-directed-t1/output 2>/dev/null | tail -15; tail -30 /opt/testharness/runs/mc-tidguard-directed-t1/output/directed.log 2>/dev/null"
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-8000:])
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
