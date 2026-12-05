import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''base=/opt/testharness/runs/hyp8-net-netboot3-linuxboot/output
echo PROC; ps -o pid,etime,pcpu,stat,cmd -p $(cat $base/witness.pid 2>/dev/null) 2>/dev/null || true
echo CYC; grep -a cycprog $base/run-hyp8.log 2>/dev/null | tail -1 | sed -n "s/.*cyc=\([0-9]*\).*/cyc=\1/p"
echo UART; tail -c 1600 $base/uart.txt 2>/dev/null | tr -d "\r" | tail -45
echo VIRTIO; grep -aEi "virtio|eth[0-9]|net_dev|NET:|panic|Oops|BUG|%Error" $base/uart.txt $base/run-hyp8.log 2>/dev/null | tail -30
'''
p=r.run(cmd,capture=True,check=False,timeout=30);print(p.stdout);r.close()
