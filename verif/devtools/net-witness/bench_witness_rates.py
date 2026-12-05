import sys,time,re
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
Ds=['hyp8-bootwitness-camref-openwrt64sbi1m','hyp8-bootwitness-camref-openwrt64sbi1mup','hyp8-bootwitness-camref-canonical800']
r=th.Remote(th.HOST);r.start_master()
def read():
 out={}
 for d in Ds:
  p=r.run('grep cycprog /opt/testharness/runs/'+d+'/output/run-hyp8.log 2>/dev/null | tail -1',capture=True,check=False,timeout=15)
  m=re.search(r'cyc=(\d+)',p.stdout);out[d]=int(m.group(1)) if m else 0
 return out
a=read();time.sleep(60);b=read()
for d in Ds:print(d,a[d],b[d],(b[d]-a[d])/60.0,'cyc/s')
p=r.run('uptime;ps -eo pcpu,cmd|grep Variane_testharness|grep -v grep',capture=True,check=False,timeout=15);print(p.stdout)
r.close()
