import sys
sys.path.insert(0,"verif/regress/remote")
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="echo XPG; tail -3 /opt/testharness/runs/mc-directed-l3pf4xpg-t1/output/mc_l3_stride_scan.log 2>/dev/null; echo XPGJSON; grep mc_l3_stride_scan /opt/testharness/runs/mc-directed-l3pf4xpg-t1/output/mc-directed-results.json 2>/dev/null | head -2; echo XPGQ; tail -3 /opt/testharness/runs/mc-directed-l3pf4xpgq-t1/output/mc_l2_write_read.log 2>/dev/null; echo XPGQJSON; ls /opt/testharness/runs/mc-directed-l3pf4xpgq-t1/output/mc_l3_stride_scan.log 2>/dev/null; echo XPGQR; ls -l /opt/testharness/runs/hyp8-witness-l3pf4xpgqr/output/model/Variane_testharness 2>&1 | tail -1"
p=r.run(cmd,check=False,capture=True,timeout=30); print(p.stdout); r.close()
