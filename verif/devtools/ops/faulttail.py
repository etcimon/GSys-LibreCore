import re
path='/opt/testharness/runs/hyp8-bootwitness-1cpu-rvfi/output/trace_rvfi_hart_00.dasm'
# read the last ~4000 lines efficiently
import os
sz=os.path.getsize(path)
lines=[]
with open(path,'rb') as f:
    f.seek(max(0,sz-200000))
    data=f.read().decode(errors='replace')
lines=data.splitlines()
print('tail lines captured:', len(lines))
# extract core instructions with pcs and any mem access
out=[]
curpc=None
for l in lines:
    m=re.match(r'core\s+0: 0x([0-9a-f]+) \((0x)?([0-9a-f]+)\)\s*(\S*)', l)
    if m:
        curpc=int(m.group(1),16)
        out.append((curpc, m.group(3), m.group(4) or '', ''))
    mm=re.search(r'mem 0x(?:00000000)?([0-9a-f]+)(?:\s+0x([0-9a-f]+))?', l)
    if mm and out:
        pc,insn,dasm,_=out[-1]
        out[-1]=(pc,insn,dasm,'mem=%s val=%s'%(mm.group(1),mm.group(2)))
# print last 30 instructions
for pc,insn,dasm,mem in out[-30:]:
    print('%x: %s %s %s'%(pc,insn,dasm,mem))
