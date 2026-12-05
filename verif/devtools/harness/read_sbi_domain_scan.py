import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='sed -n "600,700p" /opt/testharness/smt2pkg/out/opensbi-fastmemcpy/lib/sbi/sbi_domain.c';p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
