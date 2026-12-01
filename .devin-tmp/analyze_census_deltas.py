import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import re
log='/opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/run-hyp8.log'
lines=open(log,errors='replace').read().splitlines()
rows=[]
cur={}
for ln in lines:
 if '[stall-census] periodic cyc=' not in ln: continue
 m=re.search(r'cyc=(\d+)',ln);cyc=int(m.group(1))
 if ' mem:' in ln and rows and rows[-1][0]==cyc:
  rows[-1][1].update({'dmiss':int(re.search(r'dmiss=(\d+)',ln).group(1)),'dc_req':int(re.search(r'dc_req=(\d+)',ln).group(1)),'mshr_full':int(re.search(r'mshr_full=(\d+)',ln).group(1)),'wbuf_full':int(re.search(r'wbuf_full=(\d+)',ln).group(1)),'ldbuf_full':int(re.search(r'ldbuf_full=(\d+)',ln).group(1))})
  continue
 d={}
 for k in ['ret','ack_cyc','ack_full','empty']:
  m=re.search(k+r'=(\d+)',ln);d[k]=int(m.group(1)) if m else 0
 for k in ['st_sb','ex','csr','halt','oth']:
  m=re.search(r'\b'+k+r'=(\d+)',ln);d['held_'+k]=int(m.group(1)) if m else 0
 rows.append((cyc,d))
print('rows',len(rows))
for (c0,a),(c1,b) in zip(rows,rows[1:]):
 dc=c1-c0
 if dc<=0:continue
 keys=set(a)|set(b)
 delta={k:b.get(k,0)-a.get(k,0) for k in keys}
 print(c0//1000000,'to',c1//1000000,'dc',dc,'ipc',round(delta.get('ret',0)/dc,3),'ret',delta.get('ret',0),'ackcyc%',round(delta.get('ack_cyc',0)*100/dc,1),'ackfull%',round(delta.get('ack_full',0)*100/dc,1),'empty%',round(delta.get('empty',0)*100/dc,1),'st_sb%',round(delta.get('held_st_sb',0)*100/dc,1),'dmiss',delta.get('dmiss'),'dc_req',delta.get('dc_req'),'mshr_full%',round(delta.get('mshr_full',0)*100/dc,1),'ldbuf_full%',round(delta.get('ldbuf_full',0)*100/dc,1))
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
