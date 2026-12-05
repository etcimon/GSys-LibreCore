from pathlib import Path
import re,bisect,os
syms=[]
for line in Path('/opt/testharness/v2e-min/openwrt.kallsyms.fixed2').read_text().splitlines():
 a,t,n=line.split(' ',2); syms.append((int(a,16),n))
addrs=[x[0] for x in syms]
def lookup(pc):
 if not (0xffffffff80000000 <= pc < 0xffffffff80900000): return '-'
 i=bisect.bisect_right(addrs,pc)-1
 if i<0:return '-'
 a,n=syms[i]; return f'{n}+0x{pc-a:x}'
for tag in ['netbootw17diag','netbootw18full','netbootw20quietstrict','netbootw21diag8','netbootw22nozero']:
 p=Path(f'/opt/testharness/runs/hyp8-netwitness-{tag}/output/run-hyp8.log')
 print('TAG',tag)
 if not p.exists(): print(' missing'); continue
 data=p.read_bytes()[-250000:].decode('utf-8','replace')
 ms=re.findall(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)',data)
 for cyc,ret,pcs in ms[-8:]:
  pc=int(pcs,16)
  print(' ',cyc,ret,pcs,lookup(pc))
 print(' count',len(ms),'last',ms[-1][:2] if ms else '-')
