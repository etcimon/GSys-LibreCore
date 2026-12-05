echo integ2; echo objs=$(find /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix2/output/model -name '*.o' 2>/dev/null|wc -l)/$(find /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix2/output/model -name '*.cpp' 2>/dev/null|wc -l); grep -E '"status"|"rc"|modelSha256' /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix2/output/results.json 2>/dev/null|head -6
echo mini1; grep cycprog /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfixmini64-200/output/run-hyp8.log 2>/dev/null|tail -1; cat /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfixmini64-200/output/exact-watch.log 2>/dev/null|tail -4
echo canon; python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
print(db.execute('select last_cycle,verdict from run where tag=?',('hyp8-bootwitness-camref-canonical2500r',)).fetchone())
PY
