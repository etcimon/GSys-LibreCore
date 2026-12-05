ps -eo pid,stat,etime,args | grep -E 'ingest|bootwatch|autostop-canonical|postpass_capacity|exact_watch.py' | grep -v grep
echo bootwatchlog; tail -8 /opt/testharness/runs/bootwatch*.log 2>/dev/null || true
echo autostoplog; tail -8 /opt/testharness/runs/autostop-canonical.log 2>/dev/null || true
echo postpass; tail -8 /opt/testharness/runs/postpass-capacity-watch.log 2>/dev/null || true
