python3 - <<'PY'
from pathlib import Path
p=Path('/tmp/autostop-canonical.py')
s=p.read_text();tag='hyp8-bootwitness-camref-openwrtinitblj12r2-800'
if tag not in s:
 s=s.replace("'hyp8-bootwitness-camref-storamicbopt4-2500'","'hyp8-bootwitness-camref-storamicbopt4-2500','"+tag+"'")
 p.write_text(s)
 print('updated')
else: print('already')
PY
for p in $(pgrep -f '^python3 /tmp/autostop-canonical.py$' || true); do kill $p 2>/dev/null || true; done
sleep 1
nohup python3 /tmp/autostop-canonical.py >/tmp/autostop-canonical.out 2>&1 < /dev/null & echo autostop=$!
grep -o 'hyp8-bootwitness-[A-Za-z0-9._-]*' /tmp/autostop-canonical.py | sort -u | tr '\n' ' '; echo
