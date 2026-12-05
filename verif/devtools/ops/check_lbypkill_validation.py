import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd='''echo MODEL; sha256sum /opt/testharness/runs/hyp8-integ-poshead-lbypkill/output/model/Variane_testharness 2>/dev/null
echo DIRECTED; find /opt/testharness/runs/mc-lbypkill-directed-t1/output -maxdepth 2 -type f -name 'results.json' -o -name '*.log' 2>/dev/null | head -10; cat /opt/testharness/runs/mc-lbypkill-directed-t1/output/results.json 2>/dev/null | head -80
echo BOOT; ls -lh /opt/testharness/runs/hyp8-bootwitness-lbypkill-1cpu/output/run-hyp8.log 2>/dev/null; tail -30 /opt/testharness/runs/hyp8-bootwitness-lbypkill-1cpu/output/run-hyp8.log 2>/dev/null | tr '\r' '\n' | grep -E '\[cycprog\]|Linux version|Memory:|Oops|FAILED|ERROR|hang\]' | tail -10
echo PROCS; ps auxww | grep -E 'lbypkill' | grep -v grep | head -15'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-12000:])
finally:r.close()
