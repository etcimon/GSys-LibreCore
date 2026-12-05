python3 - <<'PY'
from pathlib import Path
old='hyp8-bootwitness-camref-stqloopfixmini64-200'
new='hyp8-bootwitness-camref-stqloopfixmini64-200 hyp8-bootwitness-camref-stqloopfix2mini64-200'
# auto-ingest uses space-separated shell list
p=Path('/tmp/auto-ingest-active.sh')
s=p.read_text()
if 'stqloopfix2mini64' not in s:
    s=s.replace(old,new)
    p.write_text(s)
# python list scripts use quoted entries
for fn in ['/tmp/bootwatch_active.py','/tmp/autostop-canonical.py']:
    p=Path(fn);s=p.read_text()
    if 'stqloopfix2mini64' not in s:
        s=s.replace("'"+old+"'","'"+old+"','hyp8-bootwitness-camref-stqloopfix2mini64-200'")
        p.write_text(s)
print('updated')
PY
kill 1920867 1920868 1920869 2>/dev/null || true
sleep 1
cd /opt/testharness
nohup /tmp/auto-ingest-active.sh >/tmp/auto-ingest-active.out 2>&1 </dev/null & echo $! >/tmp/auto-ingest-active.pid
nohup python3 /tmp/bootwatch_active.py >/tmp/bootwatch_active.out 2>&1 </dev/null & echo $! >/tmp/bootwatch_active.pid
nohup python3 /tmp/autostop-canonical.py >/tmp/autostop-canonical.out 2>&1 </dev/null & echo $! >/tmp/autostop-canonical.pid
sleep 1
echo ingest=$(cat /tmp/auto-ingest-active.pid) bootwatch=$(cat /tmp/bootwatch_active.pid) autostop=$(cat /tmp/autostop-canonical.pid)
ps -o pid,stat,args -p $(cat /tmp/auto-ingest-active.pid),$(cat /tmp/bootwatch_active.pid),$(cat /tmp/autostop-canonical.pid) 2>/dev/null
grep -o 'stqloopfix2mini64-200' /tmp/auto-ingest-active.sh /tmp/bootwatch_active.py /tmp/autostop-canonical.py
