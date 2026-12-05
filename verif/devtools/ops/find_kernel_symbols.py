import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 cmd="find /opt/testharness -name 'vmlinux' -o -name 'System.map*' 2>/dev/null | head -20; ls -lh /opt/testharness/runs/fw1cpu-stage/output 2>/dev/null | head"
 p=r.run(cmd,check=False,capture=True,timeout=30); print(p.stdout)
finally:r.close()
