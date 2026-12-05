import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="ls -d /opt/testharness/runs/*rvfi* 2>/dev/null | tail -30; echo FILES; for d in /opt/testharness/runs/*rvfi*/output; do echo ===$d; ls -lh $d/trace* $d/run-hyp8.log 2>/dev/null | head -10; done"
 p=r.run(cmd,check=False,capture=True,timeout=25)
 print(p.stdout)
finally:r.close()
