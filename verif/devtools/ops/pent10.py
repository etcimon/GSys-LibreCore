import re
path='/opt/testharness/runs/hyp8-bootwitness-rvfideep/output/trace_rvfi_hart_00.dasm'
ln=0
firstw=None; firstr=None; curpc=0
ev=[]
with open(path,errors='replace') as f:
    for l in f:
        ln+=1
        m=re.match(r'core\s+0: 0x([0-9a-f]+)',l)
        if m: curpc=int(m.group(1),16)
        mm=re.search(r'mem 0x(?:00000000)?(88[0-9a-f]{6})',l)
        if mm:
            a=int(mm.group(1),16)
            if 0x88000000<=a<0x88010000:
                isw='sw' in l or 'sd ' in l or 'sh ' in l or 'sb ' in l
                # better: writes show 'mem 0xADDR 0xVAL' stores have value after addr too; loads print reg val. hard — instead capture pc
                ev.append((ln,curpc,a,l[:40]))
                if len(ev)>400000: break
print('total 0x8800xxxx accesses:', len(ev))
if ev:
    print('first at line',ev[0][0],'pc=%x'%ev[0][1],'addr=%x'%ev[0][2], ev[0][3])
    print('first pc hist:')
    from collections import Counter
    c=Counter(p for _,p,_ ,_ in ev[:2000])
    for p,n in c.most_common(5): print('  pc=%x: %d'%(p,n))
