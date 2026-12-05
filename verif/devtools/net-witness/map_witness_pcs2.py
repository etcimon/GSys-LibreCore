from pathlib import Path
import re,bisect,collections
syms=[]
for line in Path('/opt/testharness/v2e-min/openwrt.kallsyms.fixed2').read_text().splitlines():
 try:
  a,t,n=line.split(' ',2); syms.append((int(a,16),n))
 except ValueError: pass
syms.sort(); addrs=[x[0] for x in syms]
def lookup(pc):
 if not (0xffffffff80000000 <= pc < 0xffffffff80900000): return '-'
 i=bisect.bisect_right(addrs,pc)-1
 if i<0:return '-'
 a,n=syms[i]; return f'{n}+0x{pc-a:x}'
for tag in ['netbootw22nozero','netbootw23nog_nl']:
 p=Path(f'/opt/testharness/runs/hyp8-netwitness-{tag}/output/run-hyp8.log')
 print('TAG',tag)
 if not p.exists(): print(' missing'); continue
 data=p.read_bytes()[-350000:].decode('utf-8','replace')
 ms=re.findall(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)',data)
 print(' samples',len(ms),'range',ms[0][:2] if ms else '-',ms[-1][:2] if ms else '-')
 counts=collections.Counter()
 exact=collections.Counter()
 for cyc,ret,pcs in ms:
  pc=int(pcs,16); counts[lookup(pc).split('+')[0]]+=1; exact[lookup(pc)]+=1
 print(' unknown-pcs')
 unk=collections.Counter()
 for cyc,ret,pcs in ms:
  if lookup(int(pcs,16))=='-': unk[pcs]+=1
 for n,c in unk.most_common(10): print(' ',c,n)
 print(' hot-symbols')
 for n,c in counts.most_common(12): print(' ',c,n)
 print(' hot-exact')
 for n,c in exact.most_common(8): print(' ',c,n)
 print(' tail')
 for cyc,ret,pcs in ms[-8:]:
  print(' ',cyc,ret,pcs,lookup(int(pcs,16)))
