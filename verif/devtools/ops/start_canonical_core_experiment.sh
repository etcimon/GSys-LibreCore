date -u +%FT%TZ
python3 - <<'PY'
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtblshzmini64-500']:
 print(tag,con.execute('select last_cycle,ingested_utc from run where tag=? and test="boot"',(tag,)).fetchone())
con.close()
PY
kill -STOP 1178074 2>/dev/null || true
taskset -pc 0,1 216539 || true
echo mini_state $(awk '/^State:/{print $2,$3}' /proc/1178074/status 2>/dev/null)
taskset -pc 216539 2>/dev/null || true
