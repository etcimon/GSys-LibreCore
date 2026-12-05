import re
path='/opt/testharness/runs/hyp8-bootwitness-rvfideep/output/trace_rvfi_hart_00.dasm'
ln=0
curpc=0
seq=[]
with open(path,errors='replace') as f:
    for l in f:
        ln+=1
        if ln<2400000: continue
        if ln>2600000: break
        m=re.match(r'core\s+0: 0x([0-9a-f]+)', l)
        if m: curpc=int(m.group(1),16)
        mm=re.search(r'mem 0x(?:00000000)?([0-9a-f]{8}) (0x)?([0-9a-f]+)', l)
        if mm and curpc and 0x80012800<=curpc<0x80012a00:
            a=int(mm.group(1),16)
            if 0x88000000<=a<0x88002000:
                seq.append((ln,curpc,a))
print('captured', len(seq), 'scan accesses in 0x88000000 region')
# print first 24 in sequence
for ln,pc,a in seq[:24]:
    print('line%d pc=%x addr=%x'%(ln,pc,a))
# monotonic?
addrs=[a for _,_,a in seq]
inc=sum(1 for i in range(1,len(addrs)) if addrs[i]>addrs[i-1])
print('increasing steps:', inc, 'of', len(addrs)-1)
