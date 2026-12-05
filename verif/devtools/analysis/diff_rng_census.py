import sys,re
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd="grep -a 'stall-census. periodic' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitrngsstc12-800/output/run-hyp8.log | tail -8"
p=r.run(cmd,capture=True,check=False,timeout=30)
rows=[]
for line in p.stdout.splitlines():
 m=re.search(r'cyc=(\d+).*retired ld=(\d+) st=(\d+) alu=(\d+) br=(\d+) mul=(\d+) csr=(\d+) fpu=(\d+) oth=(\d+)',line)
 if m: rows.append((int(m.group(1)),list(map(int,m.groups()[1:]))))
if len(rows)>=2:
 a,b=rows[0],rows[-1]
 print('range',a[0],b[0],'dcyc',b[0]-a[0])
 print('labels ld st alu br mul csr fpu oth')
 print('start',a[1]);print('end  ',b[1]);print('delta',[y-x for x,y in zip(a[1],b[1])])
r.close()
