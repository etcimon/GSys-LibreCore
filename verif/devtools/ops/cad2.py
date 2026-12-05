import re
path='/opt/testharness/runs/hyp8-bootwitness-rvfideep/output/trace_rvfi_hart_00.dasm'
# copy struct root at 0x88000038; count reads per 500k-line window + total scan instr fraction per window
import collections
rootreads=collections.Counter()
scaninstr=collections.Counter()
totinstr=collections.Counter()
ln=0
with open(path,errors='replace') as f:
    for l in f:
        ln+=1
        w=ln//1000000  # 1M-line windows
        m=re.match(r'core\s+0: 0x([0-9a-f]+)',l)
        if m:
            totinstr[w]+=1
            pc=int(m.group(1),16)
            if 0x80012500<=pc<0x80014200: scaninstr[w]+=1
        if 'mem 0x000000008800003' in l or 'mem 0x8800003' in l:
            mm=re.search(r'mem 0x(?:00000000)?88000(03[89abcdef])',l)
            if mm: rootreads[w]+=1
print('window(1M lines) | instrs | scan% | rootreads')
for w in sorted(totinstr):
    t=totinstr[w]; s=scaninstr.get(w,0)
    print('w%d: %d instrs, scan %.0f%%, rootreads %d'%(w,t,100*s/max(t,1),rootreads.get(w,0)))
print('total lines', ln)
