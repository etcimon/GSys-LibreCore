import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd=r"find /opt/testharness/runs/hyp8-net-coherent-firmware2/output/build-linux-scalar -type f \( -name 'vmlinux' -o -name 'Image' -o -name 'System.map' \) -printf '%p %s\n' 2>/dev/null | head -30"
p=r.run(cmd,capture=True,check=False,timeout=20)
print(p.stdout);print(p.stderr);r.close()
