python3 - <<'PY'
from pathlib import Path
new='hyp8-bootwitness-camref-openwrtinitxrdzfast0imc-800'
old='hyp8-bootwitness-camref-openwrtinitxrdl7-800'
# reduced ingestion: replace parked xrdl7 with active mc witness
p=Path('/tmp/auto-ingest-active.sh')
s=p.read_text()
if new not in s:
 s=s.replace('hyp8-bootwitness-camref-openwrtblshzmini64-500 hyp8-bootwitness-camref-openwrtinitxrdl7-800',f'hyp8-bootwitness-camref-openwrtblshzmini64-500 {new}')
 p.write_text(s)
# canonical autostop: add mc if absent
p=Path('/tmp/autostop-canonical.py')
s=p.read_text()
if new not in s:
 s=s.replace(", 'hyp8-bootwitness-camref-openwrtinitxrdl7-800']",f", '{old}', '{new}']")
 p.write_text(s)
# bootwatch: add mc if absent
p=Path('/tmp/bootwatch_active.py')
s=p.read_text()
if new not in s:
 s=s.replace("'hyp8-bootwitness-camref-openwrtinitxrdl7-800'",f"'{old}', '{new}'")
 p.write_text(s)
print('updated')
PY
# restart the shell ingestion loop so the membership edit takes effect
pkill -f 'bash /tmp/auto-ingest-active.sh' 2>/dev/null || true
sleep 1
nohup bash /tmp/auto-ingest-active.sh >/tmp/auto-ingest-active.out 2>&1 &
echo autoingest=$!
grep 'for tag' /tmp/auto-ingest-active.sh
grep -o 'hyp8-bootwitness-camref-openwrtinitxrdzfast0imc-800' /tmp/autostop-canonical.py /tmp/bootwatch_active.py | head
