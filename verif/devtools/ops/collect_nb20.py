import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="cat /opt/testharness/runs/netboot20-validpcs-postfinal.log; echo LINTS; for f in /opt/testharness/runs/hyp8-net-netboot20-validpcs-pgo-build/output/lint-*.log; do echo $f errors=$(grep -c '%Error' $f 2>/dev/null || echo na); done; echo RESULTS; grep -E 'netDataWidth|netCacheInvalEn|netPcsLoopback|netGearboxLoopback' /opt/testharness/runs/hyp8-net-netboot20-validpcs-pgo-build/output/results.json 2>/dev/null | head"
p=r.run(cmd,capture=True,check=False,timeout=15)
print(p.stdout); print(p.stderr); r.close()
