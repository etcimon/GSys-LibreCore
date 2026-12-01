import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='''
python3 - <<'PY'
from pathlib import Path
wp=Path('/tmp/bootwatch_active.py')
if wp.exists():
 s=wp.read_text()
 if 'hyp8-bootwitness-camref-openwrtblsh1m400' not in s:
  s=s.replace("'hyp8-bootwitness-camref-openwrtblsh300'","'hyp8-bootwitness-camref-openwrtblsh300','hyp8-bootwitness-camref-openwrtblsh1m400'")
  wp.write_text(s)
ip=Path('/tmp/auto-ingest-active.sh')
if ip.exists():
 s=ip.read_text()
 if 'hyp8-bootwitness-camref-openwrtblsh1m400' not in s:
  s=s.replace('hyp8-bootwitness-camref-openwrtblsh300 ','hyp8-bootwitness-camref-openwrtblsh300 hyp8-bootwitness-camref-openwrtblsh1m400 ')
  ip.write_text(s)
