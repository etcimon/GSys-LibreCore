import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run('ls -la /opt/testharness/runs/hyp8-integ-poshead-lbypkill/data 2>&1; du -sh /opt/testharness/runs/hyp8-integ-poshead-lbypkill/data/* 2>&1 | head; find /opt/testharness/runs/hyp8-integ-poshead-lbypkill/data/closure-poshead -maxdepth 1 -ls 2>&1 | head',check=False,capture=True)
 print(p.stdout)
 print(p.stderr[-500:])
finally:r.close()
