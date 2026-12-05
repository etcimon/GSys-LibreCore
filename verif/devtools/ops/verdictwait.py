import re, os, time
# fires when: 1cpu uart>0 (banner!) OR 1cpu passes 20M cycles (verdict: no acceleration)
deadline=time.time()+90*60
verdict='timeout'
while time.time()<deadline:
    p='/opt/testharness/runs/hyp8-bootwitness-1cpu/output/run-hyp8.log'
    d=open(p,'rb').read() if os.path.exists(p) else b''
    c=re.findall(rb'cyc=(\d+)', d)
    u=re.findall(rb'\[uart\] (.)', d, re.DOTALL)
    cur=int(c[-1]) if c else 0
    if len(u)>0:
        verdict='BANNER at cyc %s' % c[-1].decode()
        break
    if cur>=20000000:
        verdict='NO-BANNER at 20M — no acceleration'
        break
    time.sleep(240)
with open('/tmp/verdict.txt','w') as f:
    f.write(verdict+'\n')
    # snapshot all chains
    for tag in ['hyp8-bootwitness-xl10b','hyp8-bootwitness-rvfideep','hyp8-bootwitness-1cpu']:
        p='/opt/testharness/runs/%s/output/run-hyp8.log'%tag
        d=open(p,'rb').read()
        c=re.findall(rb'cyc=(\d+)', d)
        r=re.findall(rb'retired=(\d+)', d)
        u=re.findall(rb'\[uart\] (.)', d, re.DOTALL)
        f.write('%s cyc %s ret %s uart %d\n'%(tag, c[-1].decode() if c else '0', r[-1].decode() if r else '0', len(u)))
print(verdict)
