import re
for tag in ['mc-directed-l3pf4xpg-t1','mc-directed-l3pf4xpgq-t1']:
 print('TAG',tag)
 try: lines=open(f'/opt/testharness/runs/{tag}/output/mc_l3_stride_scan.log',errors='replace').read().splitlines()
 except: print('missing'); continue
 rows=[]
 for l in lines:
  if '[cycprog]' not in l or 'gen_core[0]' not in l or ' hart=0 ' not in l: continue
  m=re.search(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)',l)
  if m: rows.append(tuple(map(lambda x:int(x,16) if x.startswith('80') else int(x),m.groups())))
 # safer manual
 rows=[]
 for l in lines:
  if '[cycprog]' not in l or 'gen_core[0]' not in l or ' hart=0 ' not in l: continue
  m=re.search(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)',l)
  if m: rows.append((int(m.group(1)),int(m.group(2)),m.group(3)))
 for r in rows: print(*r)
