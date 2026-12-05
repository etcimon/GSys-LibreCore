kill 1400935 2>/dev/null || true
sleep 1
ps -p 1400935 >/dev/null 2>&1 && echo orphan-still-running || echo orphan-stopped
echo starting-memtrace
/opt/testharness/runs/hyp8-storamic-memtrace-bopt4/output/run_memtrace.sh > /opt/testharness/runs/hyp8-storamic-memtrace-bopt4/output/launch.out 2>&1
rc=$?
echo memtrace_rc=$rc
cat /opt/testharness/runs/hyp8-storamic-memtrace-bopt4/output/summary.json 2>/dev/null | python3 -m json.tool 2>/dev/null | head -100
ls -lh /opt/testharness/runs/hyp8-storamic-memtrace-bopt4/output/memtrace.log 2>/dev/null
