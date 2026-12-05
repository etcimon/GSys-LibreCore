python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-openwrtinitxrd64-800 >/dev/null 2>&1 || true
python3 - <<'PY'
import sqlite3,struct,bisect,collections
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
tag='hyp8-bootwitness-camref-openwrtinitxrd64-800';rid=db.execute('select id from run where tag=?',(tag,)).fetchone()[0]
last=db.execute('select max(cycle) from pc_sample where run_id=?',(rid,)).fetchone()[0]
rows=db.execute('select cycle,pc from pc_sample where run_id=? and cycle>? order by cycle',(rid,last-5000000)).fetchall()
print('last',last,'n',len(rows),'window',rows[0][0] if rows else 0)
# parse kallsyms
b=open('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zrone','rb').read();numpos=0xe00368
num=struct.unpack_from('<Q',b,numpos)[0];pos=numpos+8;names=[]
for i in range(num):
 n=b[pos];names.append(b[pos+1:pos+1+n].decode());pos+=1+n
mark=(pos+7)&~7;nm=(num+255)//256;offpos=(mark+nm*4+7)&~7;basepos=(offpos+num*4+7)&~7
base=struct.unpack_from('<Q',b,basepos)[0];offs=struct.unpack_from('<'+str(num)+'i',b,offpos)
sy=sorted((base+o,n[1:]) for n,o in zip(names,offs));aa=[x[0] for x in sy]
cnt=collections.Counter()
for cyc,pct in rows:
 try:pc=int(pct,16)
 except:continue
 i=bisect.bisect_right(aa,pc)-1
 cnt[sy[i][1] if i>=0 else '?']+=1
for n,c in cnt.most_common(20):print(c,n)
PY
