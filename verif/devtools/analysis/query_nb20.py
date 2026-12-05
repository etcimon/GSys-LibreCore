import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="echo PROCS; ps -eo pid,args | grep -E 'netboot20-validpcs|run_hyp8_integration' | grep -v grep | head -8; echo BUILD; tail -8 /opt/testharness/runs/hyp8-net-netboot20-validpcs-pgo-build/output/build-harness.log 2>/dev/null || echo no_build_log; echo POST; cat /opt/testharness/runs/netboot20-validpcs-postfinal.log 2>/dev/null | tail -4 || true"
p=r.run(cmd,capture=True,check=False,timeout=15)
print(p.stdout)
print(p.stderr)
r.close()
