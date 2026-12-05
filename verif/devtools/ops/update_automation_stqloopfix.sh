set -eu
NEW=hyp8-bootwitness-camref-stqloopfixmini64-200
python3 - <<'PY'
from pathlib import Path
new='hyp8-bootwitness-camref-stqloopfixmini64-200'
for fn in ['/tmp/bootwatch_active.py','/tmp/autostop-canonical.py']:
 p=Path(fn); s=p.read_text()
 if new not in s:
  s=s.replace("'hyp8-bootwitness-camref-openwrtblshzmini64-500'",f"'hyp8-bootwitness-camref-openwrtblshzmini64-500','{new}'")
  p.write_text(s)
print('updated python automation')
p=Path('/tmp/auto-ingest-active.sh')
s=p.read_text()
if new not in s:
 s=s.replace('hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800; do','hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800 hyp8-bootwitness-camref-stqloopfixmini64-200; do')
 p.write_text(s)
print('updated ingest automation')
PY
for p in $(pgrep -f '/tmp/bootwatch_active.py|/tmp/autostop-canonical.py|/tmp/auto-ingest-active.sh' || true); do kill "$p" 2>/dev/null || true; done
sleep 1
nohup /tmp/auto-ingest-active.sh >/tmp/auto-ingest-active.out 2>&1 </dev/null & echo $! >/tmp/auto-ingest-active.pid
nohup python3 /tmp/bootwatch_active.py >/tmp/bootwatch_active.out 2>&1 </dev/null & echo $! >/tmp/bootwatch_active.pid
nohup python3 /tmp/autostop-canonical.py >/tmp/autostop-canonical.out 2>&1 </dev/null & echo $! >/tmp/autostop-canonical.pid
echo ingest=$(cat /tmp/auto-ingest-active.pid) bootwatch=$(cat /tmp/bootwatch_active.pid) autostop=$(cat /tmp/autostop-canonical.pid)
grep -q "$NEW" /tmp/bootwatch_active.py && grep -q "$NEW" /tmp/autostop-canonical.py && grep -q "$NEW" /tmp/auto-ingest-active.sh && echo tag-present
