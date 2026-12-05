import re
path='/opt/testharness/runs/hyp8-bootwitness-rvfideep/output/trace_rvfi_hart_00.dasm'
ln=0
vals={}
with open(path,errors='replace') as f:
    for l in f:
        ln+=1
        if ln<2000000: continue
        if ln>3300000: break
        m=re.search(r'x(\d+) 0x([0-9a-f]+) mem 0x(?:00000000)?(8800[0-9a-f]{4})', l)
        if m:
            a=int(m.group(3),16)
            if a<0x88000040 and a not in vals:
                vals[a]=int(m.group(2),16)
# reconstruct bytes
if vals:
    bs=[]
    for a in sorted(vals):
        bs.append((a, vals[a]))
    print('byte content at 0x88000000-0x88000040:')
    out=''
    for a,v in sorted(bs):
        out+='%x:%02x '%(a-0x88000000, v&0xff)
    print(out)
else:
    print('no reads captured in low region')
