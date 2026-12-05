import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''R=/opt/testharness/runs/hyp8-net-boot-precoh; echo PROC; ps -o pid,etime,pcpu,cmd -p $(cat $R/sim.pid 2>/dev/null) 2>/dev/null || echo DONE; echo SIG; grep -aEi 'virtio|net|eth|plic|OpenWrt|Linux version|panic|oops|BUG' $R/run-hyp8.log 2>/dev/null | tail -60; echo TAIL; tail -20 $R/run-hyp8.log 2>/dev/null'''
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
