python3 - <<'PY'
import sqlite3,os
p='/opt/testharness/tracedb/hyp8-trace.sqlite'
print('db exists',os.path.exists(p),'size',os.path.getsize(p) if os.path.exists(p) else 0)
if os.path.exists(p):
 con=sqlite3.connect(p)
 for row in con.execute("select tag,test,kind,verdict,last_cycle,ingested_utc from run where tag like 'hyp8-bootwitness-camref-%' order by tag,test"):
  print(row)
 con.close()
PY
ps auxww | grep -E 'auto-ingest-active|bootwatch_active|autostop-canonical' | grep -v grep || true
