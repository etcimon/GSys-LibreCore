set -x
kill 1569843 1569844 2>/dev/null || true
sleep 1
nohup python3 /tmp/bootwatch_active.py >/tmp/bootwatch_active.out 2>&1 </dev/null & echo bootwatch=$!
nohup python3 /tmp/autostop-canonical.py >/tmp/autostop-canonical.out 2>&1 </dev/null & echo autostop=$!
sleep 1
ps -eo pid,etime,args|grep -E 'bootwatch_active|autostop-canonical'|grep -v grep
