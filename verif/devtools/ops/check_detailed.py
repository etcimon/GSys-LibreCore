import sys
sys.path.insert(0,"verif/regress/remote")
import testharness_proxy as th
cmd = """echo PROCS; pgrep -af mc-directed-l3pf4xpg | head -15; echo XPGQ_TAIL; tail -35 /opt/testharness/runs/mc-directed-l3pf4xpgq-t1/output/mc_l2_write_read.log 2>/dev/null; echo XPGQ_RES; cat /opt/testharness/runs/mc-directed-l3pf4xpgq-t1/output/mc-directed-results.json 2>/dev/null | tail -40; echo XPGSCAN_H0; grep -E "cyc=(600000|650000|700000) hart=0" /opt/testharness/runs/mc-directed-l3pf4xpg-t1/output/mc_l3_stride_scan.log 2>/dev/null | tail -6"""
r=th.Remote(th.HOST); r.start_master()
p=r.run(cmd,check=False,capture=True,timeout=30); print(p.stdout); r.close()
