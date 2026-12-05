import re, os
path='/opt/testharness/runs/hyp8-bootwitness-1cpu-rvfi/output/trace_rvfi_hart_00.dasm'
sz=os.path.getsize(path)
# scan the last 40MB of trace for loads with misaligned addresses
data=open(path,'rb').read()
start=max(0,sz-40000000)
chunk=data[start:].decode(errors='replace')
lines=chunk.splitlines()
curpc=0; curinsn=0
hits=[]
for l in lines:
    m=re.match(r'core\s+0: 0x([0-9a-f]+) \(([0-9a-fx]+)\)', l)
    if m:
        curpc=int(m.group(1),16); curinsn=int(m.group(2),16) if m.group(2).startswith('0x')==False else int(m.group(2),16)
    mm=re.search(r'\((0x[0-9a-f]+)\) x\d+ 0x[0-9a-f]+ mem 0x(?:00000000|ffffffff)?([0-9a-f]{8,16})', l)
    if mm:
        a=int(mm.group(2),16)
        insn=int(mm.group(1),16)
        # decode load width from insn: lw=2xxx, ld=3xxx, lh=1xxx funct3
        funct3=(insn>>12)&7
        op=insn&0x7f
        if op==0x03:  # LOAD
            align={0:1,1:2,2:4,3:8}.get(funct3,1)
            if align>1 and a%align!=0:
                hits.append((curpc,insn,a,align))
print('misaligned load hits in last 40MB:', len(hits))
for pc,insn,a,al in hits[-8:]:
    print('pc=%x insn=%08x addr=%x align=%d'%(pc,insn,a,al))
