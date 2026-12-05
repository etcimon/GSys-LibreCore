import sys,re
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd=r'''R=/opt/testharness/runs/hyp8-net-netboot2-linuxboot/output
printf 'PID '; cat $R/witness.pid 2>/dev/null || echo none
printf 'ALIVE '; pid=$(cat $R/witness.pid 2>/dev/null || echo none); [ "$pid" != none ] && kill -0 $pid 2>/dev/null && echo yes || echo no
printf 'LOG '; ls -l $R/run-hyp8.log 2>/dev/null || true
echo CYCLES; grep -Eo 'cycle[^0-9]{0,12}[0-9]{6,}' $R/run-hyp8.log 2>/dev/null | tail -3
echo VIRTIO; grep -Ein 'virtio|virtio_net|virtio-mmio|eth[0-9]|netdev|PF_PACKET|8021q' $R/run-hyp8.log 2>/dev/null | tail -30
echo ERRORS; grep -Ein '%Error|panic|oops|BUG:|not syncing|rvfi F14' $R/run-hyp8.log 2>/dev/null | tail -20
echo UARTTAIL; tail -20 $R/uart.txt 2>/dev/null'''
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
