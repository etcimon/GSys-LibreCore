import re, os
for tag in ['hyp8-bootwitness-xl10b','hyp8-bootwitness-rvfideep']:
    p='/opt/testharness/runs/%s/output/run-hyp8.log'%tag
    if not os.path.exists(p): print(tag,'no log'); continue
    d=open(p,'rb').read()
    c=re.findall(rb'cyc=(\d+)', d)
    r=re.findall(rb'retired=(\d+)', d)
    u=re.findall(rb'\[uart\] (.)', d, re.DOTALL)
    print(tag, 'cyc', c[-1].decode() if c else '0', 'ret', r[-1].decode() if r else '0', 'uart', len(u))
    td='/opt/testharness/runs/%s/output/trace_rvfi_hart_00.dasm'%tag
    if os.path.exists(td): print('  rvfi trace bytes:', os.path.getsize(td))
