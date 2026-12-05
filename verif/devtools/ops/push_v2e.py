import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
from pathlib import Path
r=th.Remote(th.HOST); r.start_master()
try:
 r.run('mkdir -p /opt/testharness/v2e-min',check=True,capture=True,timeout=10)
 r.push(Path('.devin-tmp/v2e-min.tar.gz'),'/opt/testharness/v2e-min/v2e-min.tar.gz')
 p=r.run('cd /opt/testharness/v2e-min && tar -xzf v2e-min.tar.gz && echo extracted && find vmlinux_to_elf -type f | wc -l',check=False,capture=True,timeout=20)
 print(p.stdout); print(p.stderr)
finally:r.close()
