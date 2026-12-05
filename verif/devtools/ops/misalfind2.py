import re, os
path='/opt/testharness/runs/hyp8-bootwitness-1cpu-rvfi/output/trace_rvfi_hart_00.dasm'
sz=os.path.getsize(path)
data=open(path,'rb').read()
chunk=data[max(0,sz-60000000):].decode(errors='replace')
# format: 1 0xPC (0xINSN) xRD 0xVAL mem 0xADDR   -- mem optional
pat=re.compile(r'^1 0x([0-9a-f]+) \((0x)?([0-9a-f]+)\)( x\d+ 0x[0-9a-f]+)? mem 0x([0-9a-f]+)', re.M)
hits=[]
total=0
for m in pat.finditer(chunk):
    pc=int(m.group(1),16); insn=int(m.group(3),16); addr=int(m.group(5),16)
    total+=1
    # decode width: uncompressed LOAD op=0x03; compressed: quadrant-based estimate
    if insn & 3 == 3:
        op=insn&0x7f; f3=(insn>>12)&7
        if op==0x03:
            al={0:1,1:2,2:4,3:8,4:1,5:2,6:4}.get(f3,1)
            if al>1 and addr%al!=0:
                hits.append((pc,insn,addr,al,'L'))
        elif op==0x23:
            al={0:1,1:2,2:4,3:8}.get(f3,1)
            if al>1 and addr%al!=0:
                hits.append((pc,insn,addr,al,'S'))
print('mem ops scanned:', total, 'misaligned:', len(hits))
for pc,insn,addr,al,k in hits[-10:]:
    print('%s pc=%x insn=%x addr=%x align=%d'%(k,pc,insn,addr,al))
