import re,sys
# blob struct section base 0x8001e000+0x38? From prior analysis: struct base addr, tags at offsets. Scan penetration measured as max struct offset accessed with scan pcs.
# deep100m rvfi trace
path='/opt/testharness/runs/hyp8-bootwitness-deep100m/output/trace_rvfi_hart_00.dasm'
import os
if not os.path.exists(path):
    print('no trace'); sys.exit()
# struct base: blob at 0x8001c000? find via known tag addr: END_NODE at 0x1298 -> compute base from fdt header: structoff typically 0x38. Prior worklog: blob string at 0x8001f797 etc. Assume struct base 0x8001e000? safer: scan for access range 0x8001c000-0x80020000 and report max offset relative to struct base 0x8001e038? Just report max absolute addr in blob range over time windows.
mx=0; cnt=0; per={}
win=None
sz=os.path.getsize(path)
print('trace size', sz)
with open(path,errors='replace') as f:
    idx=0
    for l in f:
        idx+=1
        if 'mem 0x8001' in l or 'mem 0x000000008001' in l:
            m=re.search(r'mem 0x(?:00000000)?(8001[ef][0-9a-f]{3})', l)
            if m:
                a=int(m.group(1),16)
                if 0x8001e000<=a<0x80020000:
                    cnt+=1
                    off=a-0x8001e000
                    if off>mx: mx=off
                    w=idx//2000000
                    per[w]=max(per.get(w,0),off)
print('blob-range accesses:',cnt,'max offset:0x%x'%mx)
for w in sorted(per)[:30]:
    print('win%d maxoff=0x%x'%(w,per[w]))
