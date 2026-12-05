import re, bisect
from pathlib import Path
from collections import Counter
syms=[]
for line in Path('/opt/testharness/v2e-min/openwrt.kallsyms.fixed2').read_text().splitlines():
    try:
        a,t,n=line.split(' ',2); syms.append((int(a,16),n))
    except: pass
syms.sort(); addrs=[x[0] for x in syms]
def sym(pc):
    i=bisect.bisect_right(addrs,pc)-1
    return syms[i][1] if i>=0 and 0xffffffff80000000<=pc<0xffffffff80900000 else '-'
pat=re.compile(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)')
for tag in ['netbootw22nozero','netbootw26patch','netbootw27ultra','netbootw28ultrarf','netbootw29maxsafe']:
    p=Path(f'/opt/testharness/runs/hyp8-netwitness-{tag}/output/run-hyp8.log')
    data=p.read_bytes()[-1200000:].decode('utf-8','replace') if p.exists() else ''
    rows=[(int(c),int(r),int(x,16)) for c,r,x in pat.findall(data)]
    rows=rows[-350:]
    c=Counter(sym(pc) for _,_,pc in rows)
    print('\n'+tag,'samples',len(rows),'range',rows[0][:2] if rows else None,rows[-1][:2] if rows else None)
    for name,n in c.most_common(18): print(n,name)
