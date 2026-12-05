import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 r.push('.devin-tmp/postpass_capacity_watch.py','/tmp/postpass_capacity_watch.py.new')
 cmd=r"""
python3 - <<'PY'
from pathlib import Path
p=Path('/tmp/postpass_capacity_watch.py.new')
s=p.read_text()
print('new-has-fix', 'positive-before-exact-pass' in s, 'cycle-backstop-pass' in s)
