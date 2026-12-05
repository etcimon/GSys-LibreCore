nohup bash /tmp/auto-ingest-active.sh >/tmp/auto-ingest-active.out 2>&1 < /dev/null & echo ingest=$!
nohup python3 /tmp/bootwatch_active.py >/tmp/bootwatch_active.out 2>&1 < /dev/null & echo bootwatch=$!
nohup python3 /tmp/autostop-canonical.py >/tmp/autostop-canonical.out 2>&1 < /dev/null & echo autostop=$!
sleep 1
ps auxww | grep -E 'auto-ingest-active|bootwatch_active|autostop-canonical' | grep -v grep || echo none-active
