path='/opt/testharness/runs/hyp8-bootwitness-rvfideep/output/trace_rvfi_hart_00.dasm'
ln=0
shown=0
with open(path,errors='replace') as f:
    for l in f:
        ln+=1
        if ln<2450000: continue
        if 'mem' in l and '88000' in l:
            print('line%d:'%ln, l.rstrip()[:150])
            shown+=1
            if shown>5: break
        if ln>2520000: break
