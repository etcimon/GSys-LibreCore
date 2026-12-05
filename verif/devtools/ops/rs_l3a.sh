python3 - <<'PY'
import sqlite3
c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for r in c.execute("select test, tag, verdict, last_cycle from run where test like '%l3%' or test like '%l2%' or test like '%inval%' or test like '%evict%' or test like '%shared_line%' order by test, id"): print(r)
PY
for f in $(ls -t /opt/testharness/runs/*/output/mc_l3*.log /opt/testharness/runs/*/output/mc_l2_write_read.log /opt/testharness/runs/*/output/mc_shared_line_resident.log 2>/dev/null | head -12); do echo "== $f"; grep -hE "mc_cache\]|SUCCESS|FAILED" $f | cut -c1-230 | head -3; done
