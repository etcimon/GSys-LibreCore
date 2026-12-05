import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="grep 'mshr_occ' /opt/testharness/runs/mc-directed-l3pf4xpgqr-t1/output/mc_l3_stride_scan.log | tail -6 | cut -c1-450"
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout,end='')
r.close()
