import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd="for f in /opt/testharness/smt2pkg/lean/g6lc-hyp8-blshj12.dts /opt/testharness/smt2pkg/lean/g6lc-hyp8-initrngj12.dts; do echo $f; wc -l -c $f; grep -c 'cpu@' $f; ls -l ${f%.dts}.dtb; done";p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
