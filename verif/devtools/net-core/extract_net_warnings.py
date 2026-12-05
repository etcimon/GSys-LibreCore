import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run('grep -n "corev_apu/net\|g6lc_net" /opt/testharness/runs/hyp8-net-current-pgo-build/output/lint-scalar.log | head -100',capture=True,check=False,timeout=15)
print(p.stdout);r.close()
