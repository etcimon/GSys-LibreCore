import sqlite3, re, collections
DB='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(DB); db.row_factory=sqlite3.Row

def rows(sql,args=()): return list(db.execute(sql,args))
def print_rows(title, rs, limit=80):
 print('\n## '+title+' rows='+str(len(rs)))
 for r in rs[:limit]: print(dict(r) if isinstance(r,sqlite3.Row) else r)

def scalar(n):
 try: return int(n or 0)
 except Exception: return 0

print('# hyp8 tracedb deep targeted research')

# A. UART milestones in scalar shell run and MC pre-fix reference.
for rid in [18,642]:
 print_rows(f'UART milestone lines run {rid}', rows('''select line_no,cycle,ktime,text from uart where run_id=? and (
 text like '%OpenSBI%' or text like '%Platform%' or text like '%Linux version%' or text like '%Command line%'
 or text like '%Freeing unused%' or text like '%Run /init%' or text like '%Kernel panic%' or text like '%Oops%'
 or text like '%G6LC_LINUX_SHELL%' or text like '%login:%' or text like '%Welcome%' or text like '%BUG:%' or text like '%WARNING:%'
 ) order by line_no limit 100''',(rid,)),100)

# B. Raw examples for all important rare/error etypes.
interesting=[
 'axi.r.untagged','axi.r.hole','axi.r.dev','axi.b',
 'ptw.fetch.phys-alias','ptw.data.phys-alias','ptw.data.null','ptw.fetch.null','ptw.data.user','ptw.fetch.user','ptw.data.kernel','ptw.fetch.kernel','ptw.fetch.noncanonical',
 'ife.priv1.cause12','ife.priv0.cause12','seqgap','wbuf.drop',
 'assert.g6lc_tlb.sv:922','assert.load_unit.sv:2048','assert.store_buffer.sv:1270',
 'tlb.FLUSH','tlb.UPD','tlb.MULTI','tlb.?','hang.fu2.op62','idle.wfi'
]
for et in interesting:
 rs=rows('''select r.id rid,r.tag,e.cycle,e.core,e.hart,e.pc,e.addr,e.aux,substr(e.raw,1,520) raw
 from event e join run r on r.id=e.run_id where e.etype=? order by e.cycle limit 4''',(et,))
 if rs: print_rows('examples '+et,rs,4)

# C. Address/PC frequency for major scalar error classes in run18 vs older scalar runs.
for rid in [18,17,16,15]:
 for cls in ['axi','ptw','ife','seqgap','wbuf']:
  rs=rows('''select etype,coalesce(addr,'') addr,coalesce(pc,'') pc,count(*) n,min(cycle) minc,max(cycle) maxc
   from event where run_id=? and class=? group by etype,addr,pc order by n desc limit 12''',(rid,cls))
  if rs: print_rows(f'frequency run {rid} class {cls}',rs,12)

# D. Hang persistence: count/max since_ack/span.  Transient one-shot dumps separate from terminal stalls.
print('\n## hang persistence classification')
for rid in [18,17,16,15,642,654,655,675,676,677]:
 out={}
 for e in rows("select etype,pc,cycle,aux from event where run_id=? and class='hang' order by cycle",(rid,)):
  m=re.search(r'since_ack=(\d+)',e['aux'] or '')
  key=(e['etype'],e['pc'] or '')
  if key not in out: out[key]=[0,0,None,None]
  x=out[key]; x[0]+=1; x[1]=max(x[1],int(m.group(1)) if m else 0); x[2]=e['cycle'] if x[2] is None else x[2]; x[3]=e['cycle']
 arr=[]
 for (et,pc),(n,maxack,first,last) in out.items():
  cls='persistent' if maxack>=100000 or (n>=5 and last-first>=5000) else 'transient'
  arr.append({'etype':et,'pc':pc,'n':n,'maxack':maxack,'first':first,'last':last,'class':cls})
 arr.sort(key=lambda x:(x['class']!='persistent',-x['maxack'],-x['n']))
 if arr: print_rows(f'hang persistence run {rid}',arr,50)

# E. Stall observer rows: final-state dumps vs age-based stalls; parse st/id/addr flags.
print('\n## stall observer classification')
for rid in [423,424,425,426,427,629,642,653,654,655,675,676,677]:
 rs=rows("select etype,cycle,addr,aux,raw from event where run_id=? and class='stall' order by cycle",(rid,))
 if not rs: continue
 summ=collections.Counter()
 examples={}
 for e in rs:
  kind='final' if e['aux']=='final' else (e['aux'] or 'other')
  summ[(e['etype'],kind)]+=1
  examples.setdefault((e['etype'],kind),e['raw'][:300])
 print('RUN',rid,'counts',dict(summ))
 print(' examples',examples)

# F. Census boot-core counter progression.  Compare retirement with flush/replay/violation/ldbuf backpressure.
print('\n## boot-core census counters')
for rid in [18,642,654,655,675,676,677]:
 rs=rows('''select cycle,hart,kind,ret,ipc,flush_cyc,lu_replay,mem_viol,ldbuf_full,substr(detail,1,180) detail
 from census where run_id=? and hart=0 order by cycle''',(rid,))
 # Keep boot-core-ish rows and milestones. Census rows include multiple cores but hart alone is ambiguous;
 # detail/scope is preserved for manual interpretation.
 sel=[]
 for r in rs:
  if r['cycle'] in (2000000,4000000,6000000,8000000,9000000,10000000,12000000,14000000,15000000,16000000,30000000,100000000,1000000000,2670000000): sel.append(dict(r))
 print_rows(f'census selected run {rid}',sel,40)

# G. Terminal event windows: all non-progress events around decisive anchors.
windows=[(642,14505433,20000),(654,14505433,20000),(655,14505433,20000),(15,317424744,1000),(16,375989307,1000),(146,170756,1000),(18,5570552,500),(18,2670917815,1000)]
for rid,center,delta in windows:
 rs=rows('''select cycle,class,etype,core,hart,pc,addr,aux,substr(raw,1,350) raw from event
 where run_id=? and class!='progress' and cycle between ? and ? order by cycle limit 120''',(rid,center-delta,center+delta))
 print_rows(f'event window run {rid} center {center} +/-{delta}',rs,120)

# H. Compare first occurrence cycle of etypes in scalar shell vs scalar no-shell cohorts.
print('\n## scalar cohort etype first-cycle matrix')
ets=rows('''select distinct etype from event e join run r on r.id=e.run_id
 where r.id in (18,17,16,15,13) and e.class in ('axi','ptw','ife','seqgap','wbuf','assert','hang') order by etype''')
for x in ets:
 et=x['etype']; row={'etype':et}
 for rid in [18,17,16,15,13]:
  v=db.execute('select count(*),min(cycle),max(cycle) from event where run_id=? and etype=?',(rid,et)).fetchone()
  row[str(rid)]=None if v[0]==0 else {'n':v[0],'first':v[1],'last':v[2]}
 print(row)

# I. PC sample clustering around kernel hotspots in scalar shell run.
print('\n## scalar shell pc_sample hotspot time clusters')
for pc in ['ffffffff80657c00','ffffffff80657bfc','ffffffff80287f6e','ffffffff802c2924']:
 rs=rows('select count(*) n,min(cycle) minc,max(cycle) maxc from pc_sample where run_id=18 and pc=?',(pc,))
 print(pc,[dict(x) for x in rs])
# Nearby PCs around the dominant 80657bfc..7c06 cluster.
rs=rows('''select pc,count(*) n,min(cycle) minc,max(cycle) maxc from pc_sample
where run_id=18 and pc between 'ffffffff80657b00' and 'ffffffff80657d00' group by pc order by pc limit 80''')
print_rows('80657bxx/7cxx cluster',rs,80)
