import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 t='hyp8-bootwitness-squashfix3-1cpu'
 cmd=f"find /opt/testharness/runs/{t} -maxdepth 2 -type f -printf '%p %s\n' 2>/dev/null | sort | head -80; echo RUNNER; sed -n '1,160p' /opt/testharness/runs/{t}/__th_py_runner__.py 2>/dev/null; echo SCRIPTS; ls -la /opt/testharness/runs/{t}/scripts 2>/dev/null; for f in /opt/testharness/runs/{t}/scripts/*; do echo ===$f; sed -n '1,80p' $f 2>/dev/null | head -80; done"
 p=r.run(cmd,check=False,capture=True,timeout=25)
 print(p.stdout)
finally:r.close()
