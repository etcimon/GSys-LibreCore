find /opt/testharness/runs -maxdepth 3 -name 'storamic-ckpt-results.json' -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -10
find /opt/testharness/remote-runs /opt/testharness/runs -maxdepth 4 -name 'leaf-result.json' -o -name '*native*ckpt*' 2>/dev/null | head -40
sqlite3 /opt/testharness/tracedb/hyp8-trace.sqlite "select tag,last_cycle,verdict from run where tag like '%ckpt%' or tag like '%storamic-native%' order by rowid desc limit 20;" 2>/dev/null || true
