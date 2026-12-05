import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''import re,os
path='/opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace3/output/run-hyp8.log'
print('size',os.path.getsize(path) if os.path.exists(path) else -1)
alloc_re=re.compile(r'\[smt-flow\] alloc cycle=(\d+) port=(\d+) id=(\d+) gen=(\d+) hart=(\d+) pc=([0-9a-f]+) insn=([0-9a-f]+) fu=(\d+) op=(\d+) rd=(\d+) rs1=(\d+) rs2=(\d+)')
wb_re=re.compile(r'\[smt-flow\] wb cycle=(\d+) port=(\d+) id=(\d+) gen=(\d+) hart=(\d+) pc=([0-9a-f]+) issued=([01]) cancelled=([01]) data=([0-9a-f]+) ex=([01])')
ret_re=re.compile(r'\[smt-flow\] retire cycle=(\d+) port=(\d+) id=(\d+) gen=(\d+) hart=(\d+) pc=([0-9a-f]+) rd=(\d+) result=([0-9a-f]+) valid=([01]) issued=([01]) drop=([01]) ex=([01]) replay=([01])')
ctl_re=re.compile(r'\[smt-flow\] control cycle=(\d+) flush=([01]) flush_unissued=([01]) resolve=([01]) mispredict=([01]) target=([0-9a-f]+)')
op_re=re.compile(r'\[smt-flow\] operands time=(\d+) port=(\d+) id=(\d+) hart=(\d+) pc=([0-9a-f]+) fu=(\d+) a=([0-9a-f]+) b=([0-9a-f]+) imm=([0-9a-f]+) forward=([01])([01])')
da_re=re.compile(r'\[disp\] alloc c=(\d+) p=(\d+) tid=(\d+) bank=(\d+) ent=(\d+) fu=(\d+) rd=(\d+) prs1=(\d+) prs2=(\d+) prd=(\d+) rs1_rdy=([01]) rs2_rdy=([01]) rs3_rdy=([01]) busy_prs1=([01]) busy_prs2=([01])')
kill_re=re.compile(r'\[disp\] kill c=(\d+)(?: port=(\d+)| bank=(\d+) ent=(\d+))? tid=(\d+) why=([^ ]+)')
wbclr_re=re.compile(r'\[disp\] wbclr c=(\d+) port=(\d+) tid=(\d+) prd=(\d+) cmt=([01])')
allocs=[]; wbs=[]; rets=[]; ctls=[]; ops=[]; dallocs=[]; kills=[]; wbclrs=[]
maxc=0
with open(path,errors='replace') as f:
 for line in f:
  # Cheap prefilter: the multi-GB wt_lookup noise does not contain these tags.
  if '[smt-flow]' in line:
   if ' alloc ' in line:
    m=alloc_re.search(line)
    if m:
     x=list(m.groups()); allocs.append({'c':int(x[0]),'port':int(x[1]),'id':int(x[2]),'gen':int(x[3]),'pc':int(x[5],16),'insn':int(x[6],16),'fu':int(x[7]),'op':int(x[8]),'rd':int(x[9]),'rs1':int(x[10]),'rs2':int(x[11])}); maxc=max(maxc,int(x[0]))
    continue
   if ' wb ' in line:
    m=wb_re.search(line)
    if m:
     x=list(m.groups()); wbs.append({'c':int(x[0]),'port':int(x[1]),'id':int(x[2]),'gen':int(x[3]),'pc':int(x[5],16),'issued':int(x[6]),'cancelled':int(x[7]),'data':int(x[8],16),'ex':int(x[9])}); maxc=max(maxc,int(x[0]))
    continue
   if ' retire ' in line:
    m=ret_re.search(line)
    if m:
     x=list(m.groups()); rets.append({'c':int(x[0]),'port':int(x[1]),'id':int(x[2]),'gen':int(x[3]),'pc':int(x[5],16),'rd':int(x[6]),'result':int(x[7],16),'valid':int(x[8]),'issued':int(x[9]),'drop':int(x[10]),'ex':int(x[11]),'replay':int(x[12])}); maxc=max(maxc,int(x[0]))
    continue
   if ' control ' in line:
    m=ctl_re.search(line)
    if m:
     x=list(m.groups()); ctls.append({'c':int(x[0]),'flush':int(x[1]),'flushu':int(x[2]),'resolve':int(x[3]),'mis':int(x[4]),'target':int(x[5],16)})
    continue
   if ' operands ' in line:
    m=op_re.search(line)
    if m:
     x=list(m.groups()); ops.append({'c':int(x[0]),'port':int(x[1]),'id':int(x[2]),'pc':int(x[4],16),'fu':int(x[5]),'a':int(x[6],16),'b':int(x[7],16),'imm':int(x[8],16),'f1':int(x[9]),'f2':int(x[10])})
    continue
  elif '[disp]' in line:
   if ' alloc ' in line:
    m=da_re.search(line)
    if m:
     x=list(m.groups()); dallocs.append({'c':int(x[0]),'p':int(x[1]),'tid':int(x[2]),'bank':int(x[3]),'ent':int(x[4]),'fu':int(x[5]),'rd':int(x[6]),'prs1':int(x[7]),'prs2':int(x[8]),'prd':int(x[9]),'rs1rdy':int(x[10]),'rs2rdy':int(x[11]),'busy1':int(x[13]),'busy2':int(x[14])}); maxc=max(maxc,int(x[0]))
    continue
   if ' kill ' in line:
    m=kill_re.search(line)
    if m:
     kills.append({'c':int(m.group(1)),'tid':int(m.group(5)),'why':m.group(6)})
    continue
   if ' wbclr ' in line:
    m=wbclr_re.search(line)
    if m:
     wbclrs.append({'c':int(m.group(1)),'port':int(m.group(2)),'tid':int(m.group(3)),'prd':int(m.group(4)),'cmt':int(m.group(5))})
    continue
print('counts alloc wb retire ctl ops dalloc kill wbclr',len(allocs),len(wbs),len(rets),len(ctls),len(ops),len(dallocs),len(kills),len(wbclrs),'maxc',maxc)
# operands records use $time, not smt_flow_cycle. Calibrate the constant
# offset using same-id same-pc alloc/operand nearest-forward pairs.
from collections import Counter
_delta_hist=Counter()
_by_ip={}
for _a in allocs:
 _by_ip.setdefault((_a['id'],_a['pc']),[]).append(_a['c'])
for _o in ops:
 for _ac in _by_ip.get((_o['id'],_o['pc']),[]):
  _d=_o['c']-_ac
  if 0<=_d<=80: _delta_hist[_d]+=1
op_time_delta=_delta_hist.most_common(1)[0][0] if _delta_hist else 0
print('op_time_delta',op_time_delta,'hist',_delta_hist.most_common(6))
# Join the architectural scoreboard generation with the rename-time physical mapping.
dmap={(x['c'],x['tid']):x for x in dallocs}
byig={}
join=miss=0
for x in allocs:
 d=dmap.get((x['c'],x['id']))
 if d:
  x.update({'prd':d['prd'],'prs1p':d['prs1'],'prs2p':d['prs2'],'bank':d['bank'],'ent':d['ent'],'busy1':d['busy1'],'busy2':d['busy2'],'rs1rdy':d['rs1rdy']})
  join+=1
 else:
  miss+=1
 byig[(x['id'],x['gen'])]=x
print('join smt-disp alloc',join,'miss',miss)
# Attach physical destinations/sources to wb/retire records through id+gen.
for arr in (wbs,rets):
 for x in arr:
  a=byig.get((x['id'],x['gen']))
  if a:
   for k in ('rd','rs1','rs2','prd','prs1p','prs2p','insn','fu','op'):
    if k in a and k not in x: x[k]=a[k]
# Exact scan-loop increment. Use writeback data, not the retirement sample:
# fast ALU ops can write back and retire in the same cycle, so the retire
# record's `result` field is still the pre-writeback scoreboard value.
SCAN_ADDI=0xffffffff80800142
scanwbs=sorted([x for x in wbs if x['pc']==SCAN_ADDI],key=lambda x:x['c'])
scanrets=sorted([x for x in rets if x['pc']==SCAN_ADDI],key=lambda x:x['c'])
print('scan_addi_wb_count',len(scanwbs),'retire_count',len(scanrets))
for x in scanwbs[-30:]:
 print('scanwb',x['c'],'id',x['id'],'g',x['gen'],'data',hex(x['data']),'align',x['data']&7,'rd',x.get('rd'),'prd',x.get('prd'),'prs1p',x.get('prs1p'),'can',x['cancelled'],'ex',x['ex'])
# Bad signature: the scan cursor becomes a code address and/or loses table alignment.
bad=None
for x in scanwbs:
 code=(0xffffffff80800000 <= x['data'] <= 0xffffffff80810000)
 misalign=(x['data']&7)!=0
 if code or misalign:
  bad=x; break
if bad is None and scanwbs:
 print('no_bad_scan_addi_yet')
 # Still analyze the final scan increment if the corruption is later than the window.
 bad=scanwbs[-1]
print('chosen_center',bad)
if bad:
 center=bad['c']; lo=max(0,center-900); hi=center+160
 # Operand issue record for the bad increment.
 ac=byig.get((bad['id'],bad['gen']))
 op_candidates=[]
 for o in ops:
  oc=o['c']-op_time_delta
  if o['id']==bad['id'] and o['pc']==SCAN_ADDI and (not ac or oc>=ac['c']) and oc<=bad['c']+30:
   oo=dict(o); oo['cycle_est']=oc; op_candidates.append(oo)
 op=op_candidates[0] if op_candidates else None
 print('bad_join alloc',ac)
 print('bad_operand',op)
 if op:
  print('bad_operand_calc cyc_est',op.get('cycle_est'),'a',hex(op['a']),'b',hex(op['b']),'a+24',hex((op['a']+24)&((1<<64)-1)),'wbdata',hex(bad['data']))
 # Previous scan iteration retirements.
 prev=[x for x in scanwbs if x['c']<center]
 if prev:
  p=prev[-1]
  print('prev_scanwb',p['c'],hex(p['data']),'id',p['id'],'g',p['gen'],'prd',p.get('prd'),'prs1p',p.get('prs1p'))
 # Focus architectural/physical event ledger.
 focus_prs=set()
 if ac:
  for k in ('prs1p','prs2p','prd'):
   if ac.get(k): focus_prs.add(ac[k])
 if bad.get('prs1p'): focus_prs.add(bad['prs1p'])
 if bad.get('prd'): focus_prs.add(bad['prd'])
 print('focus_prs',sorted(focus_prs))
 print('ledger_arch_window',lo,hi)
 ev=[]
 for x in allocs:
  if lo<=x['c']<=hi and (x['rd'] in (1,8,9,18) or x.get('prd') in focus_prs or x.get('prs1p') in focus_prs or x.get('prs2p') in focus_prs or x['pc'] in (SCAN_ADDI,0xffffffff80800146,0xffffffff8080014a)):
   ev.append((x['c'],'A',x))
 for x in wbs:
  if lo<=x['c']<=hi and (x.get('rd') in (1,8,9,18) or x.get('prd') in focus_prs or x.get('prs1p') in focus_prs or x['pc'] in (SCAN_ADDI,0xffffffff80800146,0xffffffff8080014a)):
   ev.append((x['c'],'W',x))
 for x in rets:
  if lo<=x['c']<=hi and (x.get('rd') in (1,8,9,18) or x.get('prd') in focus_prs or x.get('prs1p') in focus_prs or x['pc'] in (SCAN_ADDI,0xffffffff80800146,0xffffffff8080014a)):
   ev.append((x['c'],'R',x))
 for c,k,x in sorted(ev,key=lambda z:(z[0],z[1],z[2].get("id",z[2].get("tid",0)))):
  if k=='A': print(f"{c} A id={x['id']} g={x['gen']} pc={x['pc']:x} rd={x['rd']} rs1={x['rs1']} rs2={x['rs2']} prd={x.get('prd')} prs1p={x.get('prs1p')} prs2p={x.get('prs2p')} busy1={x.get('busy1')} rdy1={x.get('rs1rdy')} insn={x['insn']:x}")
  elif k=='W': print(f"{c} W id={x['id']} g={x['gen']} pc={x['pc']:x} rd={x.get('rd')} prd={x.get('prd')} data={x['data']:x} can={x['cancelled']} ex={x['ex']} port={x['port']}")
  else: print(f"{c} R id={x['id']} g={x['gen']} pc={x['pc']:x} rd={x.get('rd')} prd={x.get('prd')} res={x['result']:x} drop={x['drop']} ex={x['ex']} rep={x['replay']}")
 print('phys_history')
 for p in sorted(focus_prs):
  print('phys',p)
  pe=[]
  for x in allocs:
   if x.get('prd')==p and lo-500<=x['c']<=hi: pe.append((x['c'],'alloc',x))
  for x in wbs:
   if x.get('prd')==p and lo-500<=x['c']<=hi: pe.append((x['c'],'wb',x))
  for x in wbclrs:
   if x['prd']==p and lo-500<=x['c']<=hi: pe.append((x['c'],'wbclr',x))
  for c,k,x in sorted(pe,key=lambda z:(z[0],z[1],z[2].get("id",z[2].get("tid",0)))):
   if k=='alloc': print(f" {c} ALLOC id={x['id']} g={x['gen']} pc={x['pc']:x} rd={x['rd']} rs1={x['rs1']} prs1p={x.get('prs1p')} insn={x['insn']:x}")
   elif k=='wb': print(f" {c} WB    id={x['id']} g={x['gen']} pc={x['pc']:x} rd={x.get('rd')} data={x['data']:x} can={x['cancelled']} ex={x['ex']}")
   else: print(f" {c} WBCLR tid={x['tid']} port={x['port']} cmt={x['cmt']}")
 print('controls')
 for x in ctls:
  if lo<=x['c']<=hi: print(x)
 print('kills_focus_ids')
 focus_ids=set()
 if ac: focus_ids.add(ac['id'])
 for x in kills:
  if lo-300<=x['c']<=hi and x['tid'] in focus_ids: print(x)
'''
 enc=base64.b64encode(remote_py.encode()).decode()
 p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=180)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-800:])
finally:r.close()
