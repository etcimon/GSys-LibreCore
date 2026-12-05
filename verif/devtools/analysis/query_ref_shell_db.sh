python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
print(db.execute('pragma table_info(run)').fetchall())
r=db.execute("select * from run where tag='hyp8-osbi-scalar-r127m'").fetchone();print('run',r)
rid=db.execute("select id from run where tag='hyp8-osbi-scalar-r127m'").fetchone()[0]
for pat in ['Please press Enter','Run /init','procd','login']:
 rows=db.execute("select cycle,class,etype,substr(raw,1,180) from event where run_id=? and raw like ? order by cycle limit 5",(rid,'%'+pat+'%')).fetchall()
 print(pat,rows)
print('classes',db.execute("select class,count(*) from event where run_id=? group by class order by count(*) desc limit 20",(rid,)).fetchall())
PY
