import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd="ls -lh /opt/testharness/runs/hyp8-net-coherent-firmware2/output/inputs/ 2>/dev/null | head -50; file /opt/testharness/runs/hyp8-net-coherent-firmware2/output/inputs/linux-payload.bin 2>/dev/null; find /opt/testharness/runs/hyp8-net-coherent-firmware2 -maxdepth 4 -type f -name 'vmlinux*' -o -name 'System.map' 2>/dev/null | head -20"
p=r.run(cmd,capture=True,check=False,timeout=15)
print(p.stdout);print(p.stderr);r.close()
