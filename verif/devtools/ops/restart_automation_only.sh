nohup /tmp/auto-ingest-active.sh >/tmp/auto-ingest-active.out 2>&1 </dev/null & echo $! >/tmp/auto-ingest-active.pid
nohup python3 /tmp/bootwatch_active.py >/tmp/bootwatch_active.out 2>&1 </dev/null & echo $! >/tmp/bootwatch_active.pid
nohup python3 /tmp/autostop-canonical.py >/tmp/autostop-canonical.out 2>&1 </dev/null & echo $! >/tmp/autostop-canonical.pid
sleep 1
echo ingest=$(cat /tmp/auto-ingest-active.pid) bootwatch=$(cat /tmp/bootwatch_active.pid) autostop=$(cat /tmp/autostop-canonical.pid)
ps -o pid,stat,args -p $(cat /tmp/auto-ingest-active.pid),$(cat /tmp/bootwatch_active.pid),$(cat /tmp/autostop-canonical.pid) 2>/dev/null
