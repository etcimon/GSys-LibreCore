import re
lines=open('/opt/testharness/runs/mc-directed-poshead-pt1-t1/output/trace_rvfi_hart_00.dasm',errors='replace').read().splitlines()
pcs=[]
for l in lines:
    m=re.match(r'core\s+0: 0x([0-9a-f]+) \((0x)?([0-9a-f]+)\)', l)
    if m: pcs.append((int(m.group(1),16), int(m.group(3),16)))
print('total core lines:', len(pcs))
print('execution flow (pc sequence):')
prev=None
for pc,insn in pcs:
    mark=''
    if prev is not None and pc!=prev+4 and pc!=prev+2:
        mark=' <-- jump/branch'
    print('%x %08x%s' % (pc, insn, mark))
    prev=pc
