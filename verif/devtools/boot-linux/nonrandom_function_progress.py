import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import re
for d in ['hyp8-bootwitness-iqkill-canonical400','hyp8-bootwitness-iqkill-fastsmall','hyp8-bootwitness-iqkill-fasttime']:
 txt=open('/opt/testharness/runs/'+d+'/output/run-hyp8.log',errors='replace').read()
 rows=[]
 for m in re.finditer(r'cyc=(\d+).*?last_pc=([0-9a-f]+)',txt):
  cyc=int(m.group(1));pc=int(m.group(2),16)
  if cyc>=45000000:rows.append((cyc,pc))
 print('===',d)
 print(' '.join(f'{c}:{pc:x}' for c,pc in rows))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=30)
open('/home/etcim/cva6-remote-runs/pc_rows.txt','w').write(p.stdout)
r.close()
# parse symbols
b=open('/home/etcim/cva6-remote-runs/payload-fasttime/payload_kernel.bin','rb').read()
import struct,bisect,collections
num=struct.unpack_from('<Q',b,0xc00368)[0];names=[];pos=0xc00370
for i in range(num):n=b[pos];names.append(b[pos+1:pos+1+n].decode());pos+=1+n
base=struct.unpack_from('<Q',b,0xcb8a58)[0];offs=struct.unpack_from('<'+str(num)+'i',b,0xc9b080)
syms=sorted((base+o,n[0],n[1:]) for n,o in zip(names,offs));addrs=[x[0] for x in syms]
def lookup(pc):
 i=bisect.bisect_right(addrs,pc)-1
 if i<0:return('?',0)
 a,t,n=syms[i];return(n,pc-a)
noise={'blake2s_compress','blake2s_update','blake2s_final','__blake2s_init.constprop.0','blake2s.constprop.0','chacha_permute','chacha_block_generic','memcpy','memset','extract_entropy.constprop.0','crng_make_state','crng_fast_key_erasure','_raw_spin_lock_irqsave','_raw_spin_unlock_irqrestore','_get_random_bytes','get_random_u32','__get_random_u32_below','get_random_bytes'}
cur=None
for line in open('/home/etcim/cva6-remote-runs/pc_rows.txt'):
 line=line.strip()
 if line.startswith('==='):
  cur=line[3:];print('\n'+cur);stats={};continue
 if not line or line.startswith('['):continue
 for x in line.split():
  try:cycs,ph=x.split(':',1);cyc=int(cycs);pc=int(ph,16)
  except:continue
  fn,off=lookup(pc)
  if fn in noise:continue
  cnt,first,last,ex=stats.get(fn,(0,cyc,cyc,pc))
  stats[fn]=(cnt+1,first,cyc,pc)
 for fn,(cnt,first,last,pc) in sorted(stats.items(),key=lambda z:z[1][2],reverse=True)[:30]:
  print(f'{fn:45s} cnt{cnt:3d} first{first//1000000}M last{last//1000000}M ex={pc:x}')
