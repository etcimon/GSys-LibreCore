import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd='''for f in /opt/testharness/src/closure-mc-l3pf4xpgqr-mshr4only/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_mc_config_pkg.sv /opt/testharness/src/closure-mc-l3pf4xpgqr-l2pfonly/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_mc_config_pkg.sv; do
 echo ===$f
 grep -E 'L2PrefetchEn|L2MshrDepth|L3MshrDepth' "$f" | head -8
done'''
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout,end='')
r.close()
