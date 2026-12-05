import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run('df -h /opt/testharness /tmp; du -sh /opt/testharness/runs/hyp8-bootwitness-sfencefix-freezetrace/output 2>/dev/null; ls -lh /opt/testharness/runs/hyp8-bootwitness-sfencefix-freezetrace/output/run-hyp8.log 2>/dev/null',check=False,capture=True,timeout=25)
 print(p.stdout)
 print(p.stderr[-500:])
finally:r.close()
