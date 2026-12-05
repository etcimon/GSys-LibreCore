import re, time
def cyc(t):
    d=open('/opt/testharness/runs/hyp8-bootwitness-%s/output/run-hyp8.log'%t,'rb').read()
    cycs=re.findall(rb'cycprog[^\n]*cyc=(\d+)', d)
    return int(cycs[-1]) if cycs else 0
a=cyc('xl10b'); a2=cyc('deep100m')
time.sleep(60)
b=cyc('xl10b'); b2=cyc('deep100m')
print('xl10b rate: %d cyc/min (%dM/hour)' % (b-a, (b-a)*60//1000000))
print('deep100m rate: %d cyc/min (%dM/hour)' % (b2-a2, (b2-a2)*60//1000000))
print('deep100m now:', b2, 'xl10b now:', b)
