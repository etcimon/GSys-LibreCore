import re, time, sys
def cyc(t):
    d=open('/opt/testharness/runs/hyp8-bootwitness-%s/output/run-hyp8.log'%t,'rb').read()
    cycs=re.findall(rb'cycprog[^\n]*cyc=(\d+)', d)
    return int(cycs[-1]) if cycs else 0
a=cyc('xl10b'); a2=cyc('deep100m')
time.sleep(90)
b=cyc('xl10b'); b2=cyc('deep100m')
with open('/tmp/rateout.txt','w') as f:
    f.write('xl10b %d cyc in 90s = %.1fM/hour\n' % (b-a, (b-a)*40/1e6))
    f.write('deep100m %d cyc in 90s = %.1fM/hour\n' % (b2-a2, (b2-a2)*40/1e6))
    f.write('deep100m at %d, xl10b at %d\n' % (b2, b))
print('done')
