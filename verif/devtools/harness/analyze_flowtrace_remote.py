import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 remote_py=r'''import re,os
path='/opt/testharness/runs/hyp8-bootwitness-squashfix3-flowtrace/output/run-hyp8.log'
print('size',os.path.getsize(path) if os.path.exists(path) else -1)
alloc_re=re.compile(r'\[smt-flow\] alloc cycle=(\d+) port=(\d+) id=(\d+) gen=(\d+) hart=(\d+) pc=([0-9a-f]+) insn=([0-9a-f]+) fu=(\d+) op=(\d+) rd=(\d+) rs1=(\d+) rs2=(\d+)')
wb_re=re.compile(r'\[smt-flow\] wb cycle=(\d+) port=(\d+) id=(\d+) gen=(\d+) hart=(\d+) pc=([0-9a-f]+) issued=([01]) cancelled=([01]) data=([0-9a-f]+) ex=([01])')
ret_re=re.compile(r'\[smt-flow\] retire cycle=(\d+) port=(\d+) id=(\d+) gen=(\d+) hart=(\d+) pc=([0-9a-f]+) rd=(\d+) result=([0-9a-f]+) valid=([01]) issued=([01]) drop=([01]) ex=([01]) replay=([01])')
ctl_re=re.compile(r'\[smt-flow\] control cycle=(\d+) flush=([01]) flush_unissued=([01]) resolve=([01]) mispredict=([01]) target=([0-9a-f]+)')
allocs=[]; wbs=[]; rets=[]; ctls=[]
with open(path,errors='replace') as f:
 for line in f:
  m=alloc_re.search(line)
  if m:
   x=list(m.groups()); allocs.append({'c':int(x[0]),'port':int(x[1]),'id':int(x[2]),'gen':int(x[3]),'pc':int(x[5],16),'insn':int(x[6],16),'fu':int(x[7]),'op':int(x[8]),'rd':int(x[9]),'rs1':int(x[10]),'rs2':int(x[11])}); continue
  m=wb_re.search(line)
  if m:
   x=list(m.groups()); wbs.append({'c':int(x[0]),'port':int(x[1]),'id':int(x[2]),'gen':int(x[3]),'pc':int(x[5],16),'issued':int(x[6]),'cancelled':int(x[7]),'data':int(x[8],16),'ex':int(x[9])}); continue
  m=ret_re.search(line)
  if m:
   x=list(m.groups()); rets.append({'c':int(x[0]),'port':int(x[1]),'id':int(x[2]),'gen':int(x[3]),'pc':int(x[5],16),'rd':int(x[6]),'result':int(x[7],16),'valid':int(x[8]),'issued':int(x[9]),'drop':int(x[10]),'ex':int(x[11]),'replay':int(x[12])}); continue
  m=ctl_re.search(line)
  if m:
   x=list(m.groups()); ctls.append({'c':int(x[0]),'flush':int(x[1]),'flushu':int(x[2]),'resolve':int(x[3]),'mis':int(x[4]),'target':int(x[5],16)})
print('counts alloc wb retire ctl',len(allocs),len(wbs),len(rets),'MAXC',max([x['c'] for x in allocs+wbs+rets],default=0))
# Kernel scan loop and parameq neighborhoods.
def interesting_pc(pc):
 return (0xffffffff808000ba <= pc <= 0xffffffff80800170) or (0xffffffff8002e8f4 <= pc <= 0xffffffff8002e980) or (0xffffffff80657e00 <= pc <= 0xffffffff80658020)
ia=[x for x in allocs if interesting_pc(x['pc'])]
iw=[x for x in wbs if interesting_pc(x['pc'])]
ir=[x for x in rets if interesting_pc(x['pc'])]
print('interesting alloc wb retire',len(ia),len(iw),len(ir))
# Print focused ledger for ra/s0/s1/s2 or scan/parameq pcs. This is intentionally
# verbose but bounded to the window near the corruption.
focus=[]
for kind,arr in [('A',allocs),('W',wbs),('R',rets)]:
 for x in arr:
  rd=x.get('rd',-1)
  if interesting_pc(x['pc']) or rd in (1,8,9,18):
   focus.append((x['c'],kind,x))
focus.sort()
print('focus_entries',len(focus))
# Find the first scan-loop s1 increment whose result is code-like rather than
# table-like. This is the architectural corruption epoch; print a tight ledger
# around it instead of an unbounded rd=1/8/9/18 dump.
addi_pcs=(0xffffffff80800142,0xffffffff80800140,0xffffffff8080013e,0xffffffff80800144)
addis=[x for x in rets if x['pc'] in addi_pcs]
bad=None
for x in addis:
 if 0xffffffff80800000 <= x['result'] <= 0xffffffff80805000:
  bad=x; break
center=(bad or (addis[-1] if addis else {'c':0,'pc':0,'result':0,'id':-1,'gen':-1,'rd':-1,'drop':0,'ex':0,'replay':0}))
print('scan_addi_count',len(addis),'bad',bad)
lo=max(0,center['c']-500); hi=center['c']+180
print('ledger_window',lo,hi)
for c,k,x in focus:
 if lo <= c <= hi:
  if k=='A':
   print(f"{c} A id={x['id']} g={x['gen']} pc={x['pc']:x} rd={x['rd']} rs1={x['rs1']} rs2={x['rs2']} fu={x['fu']} op={x['op']} insn={x['insn']:x}")
  elif k=='W':
   print(f"{c} W id={x['id']} g={x['gen']} pc={x['pc']:x} data={x['data']:x} iss={x['issued']} can={x['cancelled']} ex={x['ex']} port={x['port']}")
  else:
   print(f"{c} R id={x['id']} g={x['gen']} pc={x['pc']:x} rd={x['rd']} res={x['result']:x} drop={x['drop']} ex={x['ex']} rep={x['replay']}")
print('scan_addi_retirements')
for x in addis[-80:]:
 print(x)
print('controls_near_fault')
for x in ctls:
 if lo <= x['c'] <= hi: print(x)
'''
 enc=base64.b64encode(remote_py.encode()).decode()
 p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=90)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
