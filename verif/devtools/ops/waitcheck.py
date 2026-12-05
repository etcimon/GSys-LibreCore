import re, os, time
# wait until 1cpu passes 6M cycles or 22 min elapse, checking every 3 min
deadline=time.time()+22*60
while time.time()<deadline:
    p='/opt/testharness/runs/hyp8-bootwitness-1cpu/output/run-hyp8.log'
    d=open(p,'rb').read() if os.path.exists(p) else b''
    c=re.findall(rb'cyc=(\d+)', d)
    cur=int(c[-1]) if c else 0
    if cur>=6000000: break
    time.sleep(180)
for tag in ['hyp8-bootwitness-xl10b','hyp8-bootwitness-rvfideep','hyp8-bootwitness-1cpu']:
    p='/opt/testharness/runs/%s/output/run-hyp8.log'%tag
    d=open(p,'rb').read()
    c=re.findall(rb'cyc=(\d+)', d)
    r=re.findall(rb'retired=(\d+)', d)
    u=re.findall(rb'\[uart\] (.)', d, re.DOTALL)
    print(tag.replace('hyp8-bootwitness-',''), 'cyc', c[-1].decode() if c else '0', 'ret', r[-1].decode() if r else '0', 'uart', len(u))
