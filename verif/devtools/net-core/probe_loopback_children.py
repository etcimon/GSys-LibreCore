import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run('ps -o pid,ppid,etime,pcpu,cmd --ppid 2193448; pgrep -a -P 2193448; ps aux | grep -E "verilator.*hyp8-net-loopback" | grep -v grep | head',capture=True,check=False,timeout=15)
print(p.stdout);r.close()
