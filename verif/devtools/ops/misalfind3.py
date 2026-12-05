import re, os
path='/opt/testharness/runs/hyp8-bootwitness-1cpu-rvfi/output/trace_rvfi_hart_00.dasm'
sz=os.path.getsize(path)
data=open(path,'rb').read()
chunk=data[max(0,sz-60000000):].decode(errors='replace')
pat=re.compile(r'^1 0x([0-9a-f]+) \((0x)?([0-9a-f]+)\)( x\d+ 0x[0-9a-f]+)? mem 0x([0-9a-f]+)', re.M)
m2=[];m4=[]
for m in pat.finditer(chunk):
    addr=int(m.group(5),16)
    if addr%8: m2.append((int(m.group(1),16),int(m.group(3),16),addr))
    elif addr%4: m4.append((int(m.group(1),16),int(m.group(3),16),addr))
print('non-8-aligned:',len(m2),'non-4-aligned:',len(m4))
for pc,insn,addr in (m2+m4)[-6:]:
    print('pc=%x insn=%x addr=%x'%(pc,insn,addr))
# also: count mem lines total and how many unique low-3-bits patterns
