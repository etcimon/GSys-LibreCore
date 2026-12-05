import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="ps -eo pid,etime,args | grep -E 'netboot10-netprobe|netprobe-fw|netboot4-linuxboot' | grep -v grep | head -8; for t in hyp8-net-netboot10-netprobe hyp8-net-netboot4-linuxboot; do echo ===$t; tail -30 /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | grep -aE 'cycprog|retired|ptw-err|uart' | tail -12; done"
p=r.run(cmd,capture=True,check=False,timeout=15)
print(p.stdout); print(p.stderr); r.close()
