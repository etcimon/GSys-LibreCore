import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="echo PROCS; ps -eo pid,args | grep -E 'netboot21-gbx|run_hyp8_integration' | grep -v grep | head -5; echo BUILD; tail -10 /opt/testharness/runs/hyp8-net-netboot21-gbx-pgo-build/output/build-harness.log 2>/dev/null || echo no_build_log; echo LINT; for f in /opt/testharness/runs/hyp8-net-netboot21-gbx-pgo-build/output/lint-*.log; do echo $f errors=$(grep -c '%Error' $f 2>/dev/null); done 2>/dev/null; echo POST; cat /opt/testharness/runs/netboot21-gbx-postfinal.log 2>/dev/null | tail -5 || true"
p=r.run(cmd,capture=True,check=False,timeout=15)
print(p.stdout); print(p.stderr); r.close()
