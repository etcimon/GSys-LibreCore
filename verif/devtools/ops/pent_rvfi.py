import re
path='/opt/testharness/runs/hyp8-bootwitness-rvfideep/output/trace_rvfi_hart_00.dasm'
# scan all mem accesses to the blob struct range 0x8001e000-0x8001f800, track max offset and distribution
mx=0; cnt=0
histo={}
with open(path,errors='replace') as f:
    for l in f:
        if 'mem 0x' in l and '8001' in l:
            m=re.search(r'mem 0x(?:00000000)?(8001[0-9a-f]{4})', l)
            if m:
                a=int(m.group(1),16)
                if 0x8001e000<=a<0x8001f800:
                    cnt+=1
                    off=a-0x8001e000
                    mx=max(mx,off)
                    b=off//0x100
                    histo[b]=histo.get(b,0)+1
print('struct accesses:',cnt,'maxoff=0x%x'%mx)
for b in sorted(histo):
    print('  0x%03x-0x%03x: %d'%(b*0x100,b*0x100+0xff,histo[b]))
