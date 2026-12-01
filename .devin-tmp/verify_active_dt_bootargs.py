import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='''
for f in /opt/testharness/smt2pkg/lean/g6lc-hyp8-blshj12.dtb /opt/testharness/smt2pkg/lean/g6lc-hyp8-initrngj12.dtb; do
 echo DTB:$f
 fdtget -t s "$f" /chosen bootargs 2>/dev/null || true
 fdtget -t x "$f" /chosen rng-seed 2>/dev/null | head -1 || true
 fdtget -t x "$f" /cpus timebase-frequency 2>/dev/null || true
done
''';p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
