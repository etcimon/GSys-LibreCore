import re
path='/opt/testharness/runs/hyp8-bootwitness-rvfideep/output/trace_rvfi_hart_00.dasm'
# scan start = read of copy struct root tag at 0x88000038 (struct base = 0x88000000+0x38)
# count reads of 0x88000038-0x8800003b and gaps (in lines)
hits=[]
ln=0
with open(path,errors='replace') as f:
    for l in f:
        ln+=1
        if ln<1857112: continue  # before copy creation
        m=re.search(r'mem 0x(?:00000000)?(8800003[89ab])', l)
        if m:
            hits.append(ln)
        if ln>4500000: break
print('root-tag reads:', len(hits), 'lines scanned to', ln)
if len(hits)>5:
    gaps=[hits[i+1]-hits[i] for i in range(len(hits)-1)]
    gaps.sort()
    print('gap lines: median', gaps[len(gaps)//2], 'min', gaps[0], 'max', gaps[-1])
    small=sum(1 for g in gaps if g<50)
    print('tiny gaps(<50 lines, same-scan rereads):', small, 'of', len(gaps))
    big=[g for g in gaps if g>=50]
    print('scan-scale gaps:', len(big), 'typical', sorted(big)[len(big)//2] if big else 0)
