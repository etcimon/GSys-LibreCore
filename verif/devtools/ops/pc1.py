import re
for tag in ['hyp8-bootwitness-xl10b','hyp8-bootwitness-1cpu']:
    d=open('/opt/testharness/runs/%s/output/run-hyp8.log'%tag,errors='replace').read().splitlines()
    cp=[]
    for l in d:
        if l.startswith('[cycprog]'):
            m=re.search(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)', l)
            if m: cp.append((int(m.group(1)), int(m.group(2)), int(m.group(3),16)))
    print(tag.replace('hyp8-bootwitness-',''), 'last 4 pcs:')
    for cyc,ret,pc in cp[-4:]:
        print('  cyc=%d pc=%x'%(cyc,pc))
