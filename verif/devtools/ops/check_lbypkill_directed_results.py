import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd='''for f in /opt/testharness/runs/mc-lbypkill-directed-t1/output/*.log; do case "$f" in *.gcc.log) continue;; esac; echo ===$(basename $f); grep -E '\*\*\* (PASSED|FAILED|SUCCESS)|SB-HANG|ERROR|misaligned' "$f" 2>/dev/null | tail -5; done; echo PROC; ps auxww|grep mc-lbypkill-directed|grep Variane|grep -v grep|tail -3'''
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-12000:])
finally:r.close()
