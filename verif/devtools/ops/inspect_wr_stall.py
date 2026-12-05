import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd='''grep -E 'stall_census|notissued|inflight|retired=' /opt/testharness/runs/mc-directed-l2pfm4-t1/output/mc_l2_write_read.log 2>/dev/null | tail -12 | cut -c1-500'''
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout,end='')
r.close()
