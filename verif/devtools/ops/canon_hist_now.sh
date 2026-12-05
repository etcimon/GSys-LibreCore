python3 - <<'PY'
import sqlite3,collections,bisect
c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
rid=c.execute('select id,last_cycle from run where tag=?',('hyp8-bootwitness-camref-canonical2500r',)).fetchone()[0]
# inspect symbol images
print('images',c.execute('select image,count(*) from symbol group by image order by count(*) desc limit 8').fetchall())
# choose image with kernel symbols if present
for img,n in c.execute('select image,count(*) from symbol group by image order by count(*) desc'):
 print('img',img,n,'sample names',c.execute('select name from symbol where image=? and (name like "%jent%" or name like "%kernfs%" or name like "%keccak%") limit 5',(img,)).fetchall())
PY
