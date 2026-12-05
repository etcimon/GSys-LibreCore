r=/opt/testharness/runs/hyp8-net-netboot10-netprobe/output
ls -la $r 2>&1 | tail -30
echo LOGS
for f in $r/*.log; do echo ===$f; ls -l "$f"; tail -5 "$f" 2>/dev/null; done 2>/dev/null | head -100
echo PROCS
ps aux | grep -E 'Variane_testharness|netprobe' | grep -v grep | head -15
