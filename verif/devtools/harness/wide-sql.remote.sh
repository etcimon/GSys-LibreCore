cat > /tmp/hyp8_wide_sql_research.py <<'PY'
import sqlite3, re, collections, json, math
DB='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(DB); db.row_factory=sqlite3.Row

def q(title, sql, args=(), limit=None):
    print('\n## '+title)
    print('-- SQL: '+ ' '.join(sql.split()))
    rows=list(db.execute(sql,args))
    print(f'-- rows: {len(rows)}')
    if limit: rows=rows[:limit]
    for r in rows: print(dict(r) if isinstance(r,sqlite3.Row) else r)
    return rows

# 1. inventory
q('run inventory by kind/test/verdict','''
select kind,test,coalesce(verdict,"<null>") verdict,count(*) n,min(id) minid,max(id) maxid,
       round(sum(log_bytes)/1048576.0,1) log_mib,max(last_cycle) maxcyc
from run group by kind,test,verdict order by kind,test,n desc
''')
bootruns=q('witness boot inventory','''
select r.id,r.tag,r.int_tag,substr(r.model_sha,1,12) sha,r.last_cycle,r.verdict,r.budget,
 round(r.log_bytes/1048576.0,1) mib,
 (select count(*) from event e where e.run_id=r.id) evn,
 (select count(*) from uart u where u.run_id=r.id) uartn,
 (select count(*) from census c where c.run_id=r.id) censusn,
 (select count(*) from pc_sample p where p.run_id=r.id) pcn
from run r where r.kind="witness" and r.test="boot" order by r.id
''')

# 2. global and boot-only etype distribution
q('global event distribution','''
select e.class,e.etype,count(*) n,count(distinct e.run_id) runs,min(e.cycle) minc,max(e.cycle) maxc
from event e group by e.class,e.etype order by n desc limit 80
''',limit=80)
q('boot witness event distribution','''
select e.class,e.etype,count(*) n,count(distinct e.run_id) runs,min(e.cycle) minc,max(e.cycle) maxc
from event e join run r on r.id=e.run_id
where r.kind="witness" and r.test="boot"
group by e.class,e.etype order by n desc limit 100
''',limit=100)

# 3. recurrence across independent runs; dynamic etypes included
q('recurrent PC/error signatures in boot witnesses','''
select e.class,e.etype,coalesce(e.pc,"") pc,count(*) n,count(distinct e.run_id) runs,
 min(e.cycle) minc,max(e.cycle) maxc,
 substr(group_concat(distinct r.tag),1,180) tags
from event e join run r on r.id=e.run_id
where r.kind="witness" and r.test="boot" and e.class not in ("progress")
group by e.class,e.etype,coalesce(e.pc,"")
having runs>=2 or n>=10
order by runs desc,n desc limit 120
''',limit=120)

# 4. first/terminal events per witness boot run
print('\n## per-run non-progress event timeline anchors')
for r in bootruns:
    rid=r['id']
    anchors=[]
    for cls in ['assert','axi','ptw','ife','wbuf','seqgap','stall','hang','verdict']:
        row=db.execute('select cycle,etype,pc,addr,aux,raw from event where run_id=? and class=? order by cycle limit 1',(rid,cls)).fetchone()
        if row: anchors.append((cls,'first',dict(row)))
        row=db.execute('select cycle,etype,pc,addr,aux,raw from event where run_id=? and class=? order by cycle desc limit 1',(rid,cls)).fetchone()
        if row: anchors.append((cls,'last',dict(row)))
    print('RUN',rid,r['tag'],'verdict',r['verdict'],'last',r['last_cycle'])
    for cls,which,row in anchors:
        raw=(row.pop('raw') or '')[:220]
        print(' ',cls,which,row,'raw=',raw)

# 5. UART milestone extraction
print('\n## UART milestone summary')
for r in bootruns:
    rid=r['id']
    rows=list(db.execute('select line_no,cycle,ktime,text from uart where run_id=? order by line_no',(rid,)))
    if not rows: continue
    keys=[]
    pats=['OpenSBI','Platform','Linux version','Command line','Freeing unused','Run /init','Kernel panic','Oops','G6LC_LINUX_SHELL','login:','Welcome','initramfs','BUG:','WARNING:']
    for u in rows:
        t=u['text'] or ''
        if any(p in t for p in pats): keys.append(dict(u))
    print('RUN',rid,r['tag'],'uartn',len(rows),'first',dict(rows[0]),'last',dict(rows[-1]))
    print(' milestones',keys[:30])

# 6. scalar/MC trajectory comparison around milestones
print('\n## boot-hart progress trajectories (selected runs)')
for rid in [18,17,16,15,13,642,654,655,677,676,675]:
    rr=db.execute('select tag,last_cycle,verdict from run where id=?',(rid,)).fetchone()
    if not rr: continue
    rows=[]
    for e in db.execute("select cycle,raw from event where run_id=? and etype='progress.cycprog' order by cycle",(rid,)):
        raw=e['raw']
        if 'gen_core[0]' in raw and 'hart=0 ' in raw:
            m=re.search(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)',raw)
            if m: rows.append((int(m.group(1)),int(m.group(2)),m.group(3)))
    print('RUN',rid,rr['tag'],'verdict',rr['verdict'],'n',len(rows),'last5',rows[-5:])
    print(' milestone rows',[x for x in rows if x[0] in (1000000,5000000,9000000,13000000,14000000,14500000,15000000,20000000,50000000,100000000,300000000,1000000000,2670000000)])

# 7. Error/event details for scalar shell run 18, grouped and exemplars
for rid in [18,17,16,15,13,642,654,655]:
    rr=db.execute('select tag,verdict,last_cycle from run where id=?',(rid,)).fetchone()
    if not rr: continue
    print('\n## detailed event groups RUN',rid,rr['tag'],rr['verdict'])
    groups=list(db.execute('''select class,etype,count(*) n,min(cycle) minc,max(cycle) maxc,
       count(distinct pc) pcs,count(distinct addr) addrs
       from event where run_id=? and class not in ("progress","verdict")
       group by class,etype order by n desc limit 40''',(rid,)))
    for g in groups:
        ex=db.execute('''select cycle,core,hart,pc,addr,aux,substr(raw,1,260) raw from event
                         where run_id=? and class=? and etype=? order by cycle limit 1''',(rid,g['class'],g['etype'])).fetchone()
        print(dict(g),'example',dict(ex) if ex else None)

# 8. Census/thread liveness summaries
print('\n## thread/liveness summaries for key runs')
for rid in [18,17,16,15,13,642,654,655,677,676,675]:
    rows=list(db.execute('select * from thread where run_id=? order by core,hart',(rid,)))
    if rows: print('RUN',rid,[dict(x) for x in rows])

# 9. pc_sample distribution if present
print('\n## pc_sample region/module distribution for key runs')
for rid in [18,17,16,15,13,642,654,655,677,676,675]:
    n=db.execute('select count(*) from pc_sample where run_id=?',(rid,)).fetchone()[0]
    if not n: continue
    rows=list(db.execute('select region,count(*) n,min(cycle) minc,max(cycle) maxc,count(distinct pc) pcs from pc_sample where run_id=? group by region order by n desc limit 30',(rid,)))
    top=list(db.execute('select pc,count(*) n,min(cycle) minc,max(cycle) maxc from pc_sample where run_id=? group by pc order by n desc limit 25',(rid,)))
    print('RUN',rid,'pc_samples',n,'regions',[dict(x) for x in rows],'toppc',[dict(x) for x in top])

# 10. KV unclassified counters + identity comparison
print('\n## run kv counters/identity key rows')
for rid in [18,642,654,655,677,676,675]:
    rows=list(db.execute('select section,key,value from kv where run_id=? order by section,key limit 250',(rid,)))
    interesting=[dict(x) for x in rows if any(k in x['key'].lower()+x['section'].lower() for k in ['count','unclass','sha','model','tuning','argv','clock','assert','wbuffer','boot_lines'])]
    print('RUN',rid,interesting[:120])

# 11. RVFI anchors if present
print('\n## RVFI availability / anchor samples')
for rid in [18,642,654,655,677,676,675]:
    n=db.execute('select count(*) from rvfi where run_id=?',(rid,)).fetchone()[0]
    print('RUN',rid,'rvfi_n',n)
    if n:
        rows=list(db.execute('select * from rvfi where run_id=? order by cycle limit 3',(rid,)))
        print([dict(x) for x in rows])
PY
python3 /tmp/hyp8_wide_sql_research.py > /tmp/hyp8_wide_sql_research.txt 2>&1
wc -l /tmp/hyp8_wide_sql_research.txt
sed -n '1,220p' /tmp/hyp8_wide_sql_research.txt
