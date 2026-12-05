echo ab
cat /opt/testharness/runs/hyp8-storamic-ab-bopt5/output/summary.json 2>/dev/null || true
echo memstate $(cat /opt/testharness/runs/hyp8-storamic-memtrace-bopt5/output/state.txt 2>/dev/null || echo none)
cat /opt/testharness/runs/hyp8-storamic-memtrace-bopt5/output/summary.json 2>/dev/null || true
pgrep -af 'memtrace-bopt5|storamic-memtrace' | head -5 || true
