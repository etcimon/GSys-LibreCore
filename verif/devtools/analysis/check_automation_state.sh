ps -eo pid,stat,etime,args | grep -E 'auto-ingest-active|bootwatch_active|autostop-canonical' | grep -v grep || true
ls -l /tmp/auto-ingest-active.pid /tmp/bootwatch_active.pid /tmp/autostop-canonical.pid 2>/dev/null || true
for f in /tmp/auto-ingest-active.pid /tmp/bootwatch_active.pid /tmp/autostop-canonical.pid; do [ -f $f ] && echo $f=$(cat $f); done
grep -c stqloopfixmini64 /tmp/bootwatch_active.py /tmp/autostop-canonical.py /tmp/auto-ingest-active.sh 2>/dev/null || true
