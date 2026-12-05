import re
path='/opt/testharness/runs/hyp8-bootwitness-rvfideep/output/trace_rvfi_hart_00.dasm'
# time-split: depth histogram per 500k lines; also extract pc of scan accesses per segment
segs=[{} for _ in range(6)]
ln=0
with open(path,errors='replace') as f:
    for l in f:
        ln+=1
        if 'mem 0x' not in l: continue
        m=re.search(r'mem 0x(?:00000000)?(8001[0-9a-f]{4})', l)
        if not m: continue
        a=int(m.group(1),16)
        if 0x8001e000<=a<0x8001f800:
            off=a-0x8001e000
            depth = 0 if off<0x1298 else (1 if off<0x1774 else 2)
            # depth0: cpus subtree; depth1: past cpus-close (devices); depth2: deep tail
            s=min(ln//500000,5)
            segs[s][depth]=segs[s].get(depth,0)+1
print('lines total', ln)
print('seg | shallow(<0x1298) | device(0x1298-0x1774) | tail(>=0x1774)')
for i,s in enumerate(segs):
    print('seg%d lines %d-%d:'%(i, i*500000, (i+1)*500000), s.get(0,0), s.get(1,0), s.get(2,0))
