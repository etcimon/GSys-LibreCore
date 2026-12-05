ps -eo pid,stat,etime,args | grep -E 'auto-ingest-active|bootwatch_active|autostop-canonical' | grep -v grep
echo bootwatch-tail;tail -15 /tmp/bootwatch_active.out 2>/dev/null
echo ingest-tail;tail -10 /tmp/auto-ingest-active.out 2>/dev/null
echo autostop-tail;tail -10 /tmp/autostop-canonical.out 2>/dev/null
