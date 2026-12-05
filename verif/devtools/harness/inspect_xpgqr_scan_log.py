import sys,re
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd='''grep -E '\*\*\* \[(mc_cache|stall|smt)\]|cyc=600000|cyc=650000' /opt/testharness/runs/mc-directed-l3pf4xpgqr-t1/output/mc_l3_stride_scan.log 2>/dev/null | tail -30 | cut -c1-260'''
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout,end='')
r.close()
