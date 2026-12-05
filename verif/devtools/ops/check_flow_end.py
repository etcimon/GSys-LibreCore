import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
    cmd="grep -a -m2 'pc=ffffffff80800142' /opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace/output/run-hyp8.log; echo ---uart; tail -30 /opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace/output/uart.log 2>/dev/null; echo ---events; grep -aE 'ASSERT|fatal|wild|Unable|paging' /opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace/output/run-hyp8.log 2>/dev/null | tail -8; echo ---lastprog; grep cycprog /opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace/output/run-hyp8.log | tail -3"
    p=r.run(cmd,check=False,capture=True,timeout=60)
    print(p.stdout)
    if p.stderr: print('STDERR',p.stderr[-300:])
finally:r.close()
