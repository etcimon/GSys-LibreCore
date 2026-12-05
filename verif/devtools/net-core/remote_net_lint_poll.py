import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''R=/opt/testharness/runs/hyp8-net-integ-build; echo PID:$(cat $R/output/manual-run.pid 2>/dev/null); ps -p $(cat $R/output/manual-run.pid 2>/dev/null) -o pid,etime,cmd 2>/dev/null || true; echo ---manual; tail -30 $R/output/manual-run.log 2>/dev/null; echo ---lint; tail -40 $R/output/lint-scalar.log 2>/dev/null; echo ---results; cat $R/output/results.json 2>/dev/null | head -30'''
p=r.run(cmd,capture=True,check=False,timeout=15)
print(p.stdout);r.close()
