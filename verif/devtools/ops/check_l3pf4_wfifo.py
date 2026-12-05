import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd=r"""echo wfifo
if test -x /opt/testharness/runs/hyp8-witness-l3pf-wfifo/output/model/Variane_testharness; then echo READY; else echo building; fi
echo l3pf4log
tail -30 /opt/testharness/runs/hyp8-witness-l3pf4/output/build_driver.log 2>/dev/null
echo errors
grep -E '%Error|Assertion failed' /opt/testharness/runs/hyp8-witness-l3pf4/output/build_driver.log 2>/dev/null | tail -5 || true"""
p=r.run(cmd,check=False,capture=True,timeout=25)
print(p.stdout[-5000:])
if p.stderr: print('STDERR',p.stderr[-300:])
r.close()
