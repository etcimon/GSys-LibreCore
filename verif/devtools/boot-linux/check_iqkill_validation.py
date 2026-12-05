import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="echo BOOT; tail -15 /opt/testharness/runs/hyp8-bootwitness-iqkill-1cpu/output/run-hyp8.log 2>/dev/null; echo DIRECTED; find /opt/testharness/runs/mc-iqkill-directed-t1/output -maxdepth 2 -type f 2>/dev/null | head -15; echo PROCS; ps auxww | grep -E 'hyp8-integ-poshead-iqkill|mc-iqkill' | grep -v grep | head -12"
 p=r.run(cmd,check=False,capture=True,timeout=25)
 print(p.stdout[-9000:])
finally:r.close()
