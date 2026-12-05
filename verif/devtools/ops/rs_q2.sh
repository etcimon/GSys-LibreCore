python3 - <<'PY'
import sqlite3
c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for r in c.execute("select id,tag,test,int_tag,last_cycle,verdict,budget from run where test like '%amocas%' or test like 'zacas%' or test like 'mc_cas%' order by id"): print(r)
PY
for f in /opt/testharness/runs/mc-coverage-t2/output/zacas_amocas_d.log /opt/testharness/runs/mc-coverage-t2/output/zacas_amocas_w.log; do echo "== $f"; grep -E "SUCCESS|FAILED|mc_verdict|SB head" $f | head -4 | cut -c1-200; done
