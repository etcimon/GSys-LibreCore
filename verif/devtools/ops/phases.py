import re
d=open('/opt/testharness/runs/hyp8-bootwitness-deep100m/output/run-hyp8.log','rb').read().decode(errors='replace')
# extract (cyc, pc) pairs in order
samples=[]
for m in re.finditer(r'cyc=(\d+)[^\n]*?last_pc=00000000([0-9a-f]+)', d):
    samples.append((int(m.group(1)), int(m.group(2),16)))
print('samples', len(samples))
# key pcs of interest
keys={
 'sanitize_domain':(0x8000adac,0x8000b100),
 'uart_putc':(0x80010e54,0x80010f00),
 'memcpy':(0x80004b22,0x80004c00),
 'strlen':(0x800049c8,0x80004a00),
 'memchr':(0x80004bd8,0x80004c20),
 'scan_tags':(0x80012878,0x80012c00),
 'prop_extract':(0x80012d00,0x80013100),
 'node_by_compat':(0x80014188,0x80014200),
}
# first occurrence of each phase
for name,(lo,hi) in keys.items():
    first=[c for c,p in samples if lo<=p<hi]
    last=first[-1] if first else 0
    print('%s: first=%.1fM last=%.1fM count=%d' % (name, first[0]/1e6 if first else -1, last/1e6, len(first)))
