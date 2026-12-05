python3 - <<'PY'
import sqlite3
c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for r in c.execute("select id,tag,test,int_tag,last_cycle,verdict,log_bytes from run where test like '%l2_hot%' order by id"): print(r)
PY
for f in $(ls /opt/testharness/runs/*/output/mini_l2_hot_scan.log); do echo "== $f"; grep -E "SUCCESS|FAILED|mc_verdict|stall-census\] final.*hart=0" $f | head -3 | cut -c1-220; grep -c "xbar-aw-stall\|xbar-ar-stall" $f; done
