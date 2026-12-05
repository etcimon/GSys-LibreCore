import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''ps -eo pid,etime,cmd | grep -E 'run_hyp8_integration|hyp8-build-harness|Variane_testharness' | grep -v grep | tail -12; echo RES; cat /opt/testharness/runs/hyp8-net-netboot2-pgo-build/output/results.json 2>/dev/null | grep -E '\"status\"|modelSha256|pgo' | head -20; echo HARNESS; tail -30 /opt/testharness/runs/hyp8-net-netboot2-pgo-build/output/build-harness.log 2>/dev/null'''
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
