import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='grep -R -n "sbi_sse_process_pending_events\|sbi_sse" /opt/testharness/smt2pkg/out/opensbi-fastmemcpy/lib /opt/testharness/smt2pkg/out/opensbi-fastmemcpy/platform 2>/dev/null | head -35';p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
