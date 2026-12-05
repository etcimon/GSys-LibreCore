echo autoingest;grep 'for tag' /tmp/auto-ingest-active.sh
echo autostop_tags;python3 - <<'PY'
import re
s=open('/tmp/autostop-canonical.py').read()
print(re.findall(r'hyp8-bootwitness-[A-Za-z0-9]+',s))
PY
echo watcher;ps -eo pid,etime,args|grep -E 'bootwatch_active|autostop-canonical|auto-ingest-active'|grep -v grep
