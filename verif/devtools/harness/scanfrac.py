import re
path='/opt/testharness/runs/hyp8-bootwitness-rvfideep/output/trace_rvfi_hart_00.dasm'
total=0; scan=0; string=0; other_regions={}
# scan functions: fdt_* at 0x80012500-0x80014200; string utils sbi_memset/memchr/strlen/memcmp at 0x800049xx-0x80004cxx
with open(path,errors='replace') as f:
    for l in f:
        m=re.match(r'core\s+0: 0x([0-9a-f]+)',l)
        if not m: continue
        total+=1
        pc=int(m.group(1),16)
        if 0x80012500<=pc<0x80014200: scan+=1
        elif 0x80004900<=pc<0x80004d00: string+=1
        else:
            r=pc&0xfffff000
            other_regions[r]=other_regions.get(r,0)+1
print('total instructions:',total)
print('scan(fdt): %d = %.1f%%'%(scan,100*scan/total))
print('string utils: %d = %.1f%%'%(string,100*string/total))
print('combined scan+string: %.1f%%'%(100*(scan+string)/total))
print('top other pages:')
for p,c in sorted(other_regions.items(),key=lambda kv:-kv[1])[:6]:
    print('  %x: %d (%.1f%%)'%(p,c,100*c/total))
