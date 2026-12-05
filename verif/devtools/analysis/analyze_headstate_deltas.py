import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import re
log='/opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/run-hyp8.log'
rows=[]
for ln in open(log,errors='replace'):
 if '[stall-census] periodic cyc=' not in ln or ' mem:' in ln: continue
 cyc=int(re.search(r'cyc=(\d+)',ln).group(1));d={}
 def cap(name,src=ln):
  m=re.search(name+r'=(\d+)',src);return int(m.group(1)) if m else 0
 for k in ['ret','ack_cyc','ack_full','empty']:d[k]=cap(k)
 # capture class arrays by splitting sections
 parts=ln.split('|')
 for sect,prefix in [(1,'rc'),(3,'ni'),(4,'if')]:
  if len(parts)>sect:
   for cls in ['ld','st','alu','br','mul','csr','fpu','oth']:d[prefix+'_'+cls]=cap(cls,parts[sect])
 rows.append((cyc,d))
print('cycle-window ipc ack% full% empty% | head-noack-percent ni_ld ni_st ni_alu ni_br if_ld if_st if_alu if_br if_csr | retired-share ld st alu br')
for (c0,a),(c1,b) in zip(rows,rows[1:]):
 if c0<52000000: continue
 dc=c1-c0;dd={k:b.get(k,0)-a.get(k,0) for k in set(a)|set(b)}
 no=dc-dd.get('ack_cyc',0)
 vals=[]
 for k in ['ni_ld','ni_st','ni_alu','ni_br','if_ld','if_st','if_alu','if_br','if_csr']:vals.append(round(dd.get(k,0)*100/max(no,1),1))
 ret=sum(dd.get('rc_'+x,0) for x in ['ld','st','alu','br','mul','csr','fpu','oth'])
 shares=[round(dd.get('rc_'+x,0)*100/max(ret,1),1) for x in ['ld','st','alu','br']]
 print(c0//1000000,'to',c1//1000000,round(dd['ret']/dc,3),round(dd['ack_cyc']*100/dc,1),round(dd['ack_full']*100/dc,1),round(dd['empty']*100/dc,1),'|',no,*vals,'|',*shares)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
