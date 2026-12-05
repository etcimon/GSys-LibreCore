import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='''
ls /opt/testharness/smt2pkg/out/opensbi-fastmemcpy/lib/utils/fdt 2>/dev/null | head
sed -n '1,220p' /opt/testharness/smt2pkg/out/opensbi-fastmemcpy/lib/utils/fdt/fdt_domain.c 2>/dev/null | sed -n '1,180p'
echo ---helper
sed -n '1,220p' /opt/testharness/smt2pkg/out/opensbi-fastmemcpy/lib/utils/fdt/fdt_helper.c 2>/dev/null | sed -n '1,160p'
''';p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout[-14000:]);r.close()
