echo before
for f in /tmp/auto-ingest-active.sh /tmp/bootwatch_active.py /tmp/autostop-canonical.py; do echo ===$f; grep -o 'hyp8-bootwitness-[A-Za-z0-9._-]*' "$f" 2>/dev/null | sort -u | tr '\n' ' '; echo; done
python3 - <<'PY'
from pathlib import Path
tag='hyp8-bootwitness-camref-openwrtinitblj12r-800'
for fn in ['/tmp/auto-ingest-active.sh','/tmp/bootwatch_active.py','/tmp/autostop-canonical.py']:
 p=Path(fn)
 if not p.exists(): continue
 s=p.read_text()
 if tag in s:
  print(fn,'already')
  continue
 # Insert next to the prior full-init tag wherever it appears.
 old='hyp8-bootwitness-camref-openwrtinitblj12-800'
 if old in s:
  # Add as a separate quoted list entry in Python or whitespace tag list in shell.
  if fn.endswith('.py'):
   s=s.replace('"'+old+'"','"'+old+'", "'+tag+'"')
   s=s.replace("'"+old+"'","'"+old+"', '"+tag+"'")
  else:
   s=s.replace(old,old+' '+tag)
  p.write_text(s)
  print(fn,'updated')
 else:
  print(fn,'prior-tag-missing')
PY
echo after
for f in /tmp/auto-ingest-active.sh /tmp/bootwatch_active.py /tmp/autostop-canonical.py; do echo ===$f; grep -o 'hyp8-bootwitness-[A-Za-z0-9._-]*' "$f" 2>/dev/null | sort -u | tr '\n' ' '; echo; done
echo restart
for p in $(pgrep -f 'auto-ingest-active.sh|bootwatch_active.py|autostop-canonical.py' || true); do kill $p 2>/dev/null || true; done
sleep 1
nohup /tmp/auto-ingest-active.sh >/tmp/auto-ingest-active.out 2>&1 < /dev/null & echo ingest=$!
nohup python3 /tmp/bootwatch_active.py >/tmp/bootwatch_active.out 2>&1 < /dev/null & echo bootwatch=$!
nohup python3 /tmp/autostop-canonical.py >/tmp/autostop-canonical.out 2>&1 < /dev/null & echo autostop=$!
