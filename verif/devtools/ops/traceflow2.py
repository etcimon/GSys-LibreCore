import re
lines=open('/opt/testharness/runs/mc-directed-poshead-pt1-t1/output/trace_rvfi_hart_00.dasm',errors='replace').read().splitlines()
pcs=[]
for l in lines:
    m=re.match(r'core\s+0: 0x([0-9a-f]+) \((0x)?([0-9a-f]+)\)', l)
    if m: pcs.append((int(m.group(1),16), int(m.group(3),16)))
# find csr instructions of interest: satp write (0x180), sfence.vma, mret (0x30200073)
# decode: csrw satp = 18051073 variants; sfence.vma = 12000073
print('--- key events:')
for i,(pc,insn) in enumerate(pcs):
    tag=''
    if insn & 0xfff00000 == 0x18000000 or (insn & 0xfffff073) in (0x18001073,0x18009073,0x1800d073,0x18011073): tag='SATP-WRITE?'
    if insn == 0x12000073: tag='SFENCE.VMA'
    if insn == 0x30200073: tag='MRET'
    if (insn & 0xfff0707f) == (0x18000000 | 0x1073): pass
    if pc == 0x800003d0: tag='TRAP-ENTRY'
    if tag or (insn & 0xfff00073)==0x18000073:
        print('idx%d pc=%x insn=%08x %s' % (i, pc, insn, tag))
print('--- last 10 pcs before trap entry:')
ti=[i for i,(pc,_) in enumerate(pcs) if pc==0x800003d0]
if ti:
    for pc,insn in pcs[max(0,ti[0]-12):ti[0]+2]:
        print('%x %08x' % (pc,insn))
