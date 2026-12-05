import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd='''echo BOOTLAST; tail -3000 /opt/testharness/runs/hyp8-bootwitness-lbypkill-1cpu/output/run-hyp8.log 2>/dev/null | tr '\r' '\n' | grep -E '\[cycprog\]|Linux version|Memory:|Oops|FAILED|ERROR' | tail -5
echo ZACAS; for f in /opt/testharness/runs/mc-lbypkill-zacas-t2/output/*.log; do case "$f" in *.gcc.log) continue;; esac; echo ===$(basename "$f"); grep -E '\*\*\* (PASSED|FAILED|SUCCESS)|tohost|fail' "$f" 2>/dev/null | tail -5; done'''
 p=r.run(cmd,check=False,capture=True,timeout=25)
 print(p.stdout[-6000:])
finally:r.close()
