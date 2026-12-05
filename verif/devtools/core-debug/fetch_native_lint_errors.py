import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run("for f in /opt/testharness/runs/native-regs-mode4-lint.log /opt/testharness/runs/native-regs-mode0-lint.log; do echo ===$f; grep -a -A3 -B2 '%Error' $f | head -120; done",capture=True,check=False,timeout=15)
 print(p.stdout); print(p.stderr)
finally:r.close()
