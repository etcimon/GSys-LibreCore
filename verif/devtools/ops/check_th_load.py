import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 p=r.run("nproc; uptime; ps -eo pid,pcpu,etime,cmd --sort=-pcpu | grep -E 'verilator|run-hyp8|Vg6lc' | grep -v grep | head -12",check=False,capture=True,timeout=20); print(p.stdout)
finally:r.close()
