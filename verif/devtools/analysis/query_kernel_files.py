import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd="find /opt/testharness/runs/hyp8-net-coherent-firmware2/output -maxdepth 5 -type f \( -name 'vmlinux' -o -name 'Image' -o -name 'System.map' -o -name '*.config' \) -printf '%p %s\n' 2>/dev/null | head -30; echo KERNELTREES; find /opt/testharness/runs/hyp8-net-coherent-firmware2/output -maxdepth 3 -type d -iname '*linux*' -print 2>/dev/null | head -20"
p=r.run(cmd,capture=True,check=False,timeout=15)
print(p.stdout);print(p.stderr);r.close()
