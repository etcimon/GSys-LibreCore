import re
lines=open('/opt/testharness/runs/mc-directed-poshead-pt1-t1/output/trace_rvfi_hart_00.dasm',errors='replace').read().splitlines()
# find mem writes (stores) in the value lines: format '3 0xPC (...) mem 0xADDR 0xVALUE' or mem rows
# look at the entries around the PTE writes: pcs 0x800002c8 (rewrite) and initial setup stores
rows=[]
cur=None
for l in lines:
    m=re.match(r'core\s+0: 0x([0-9a-f]+) \(([0-9a-fx]+)\)', l)
    if m: cur=int(m.group(1),16)
    mm=re.search(r'\)\s*mem 0x([0-9a-f]+) (0x)?([0-9a-f]+)', l)
    if mm and cur:
        rows.append((cur, int(mm.group(1),16), int(mm.group(3),16)))
print('total mem-access rows:', len(rows))
# print stores to page-table region (0x80003000-0x80005000)
for pc,a,v in rows:
    if 0x80003000<=a<0x80006000:
        print('pc=%x STORE addr=%x val=%x' % (pc,a,v))
