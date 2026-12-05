import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
from pathlib import Path
r=th.Remote(th.HOST); r.start_master()
try:
 r.push(Path('.devin-tmp/v2e-min/vmlinux_to_elf/core/kallsyms.py'),'/opt/testharness/v2e-min/vmlinux_to_elf/core/kallsyms.py')
 print('pushed')
finally:r.close()
