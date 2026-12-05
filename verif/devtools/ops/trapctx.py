lines=open('/opt/testharness/runs/mc-directed-poshead-pt1-t1/output/trace_rvfi_hart_00.dasm',errors='replace').read().splitlines()
# find first occurrence of trap handler entry 0x800003d0 — print the 20 lines before it
idx=None
for i,l in enumerate(lines):
    if '0x00000000800003d0' in l:
        idx=i; break
if idx:
    print('trap entry at trace line', idx)
    for l in lines[max(0,idx-22):idx+1]:
        print(l[:140])
