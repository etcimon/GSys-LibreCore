import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run("pgrep -f 'hyp8-net-loopback-pgo-build' | xargs -r kill; sleep 1; pgrep -af 'hyp8-net-loopback-pgo-build' || echo OBSOLETE_BUILD_STOPPED",capture=True,check=False,timeout=10)
print(p.stdout);r.close()
