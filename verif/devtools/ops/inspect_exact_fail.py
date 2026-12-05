import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 st=r.run("echo DRIVER; cat /opt/testharness/runs/mc-l1exact-q-hitmaxl2es-t1/output/driver.log 2>/dev/null; echo LS; ls -la /opt/testharness/runs/mc-l1exact-q-hitmaxl2es-t1/data 2>/dev/null | head; ls -la /opt/testharness/runs/mc-l1exact-q-hitmaxl2es-t1/scripts 2>/dev/null",check=False,capture=True,timeout=15)
 print(st.stdout); print('ERR',st.stderr,'rc',st.returncode)
finally:r.close()
