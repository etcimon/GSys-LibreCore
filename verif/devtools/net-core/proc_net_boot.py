import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run('ps -p 2352109 -o pid,etime,pcpu,pmem,rss --no-headers; ls -l /opt/testharness/runs/hyp8-net-netboot2-linuxboot/output/trace* /opt/testharness/runs/hyp8-net-netboot2-linuxboot/output/*.traces 2>/dev/null; wc -c /opt/testharness/runs/hyp8-net-netboot2-linuxboot/output/run-hyp8.log; ls /opt/testharness/runs/hyp8-net-netboot2-linuxboot/output | head',capture=True,check=False,timeout=15);print(p.stdout);r.close()
