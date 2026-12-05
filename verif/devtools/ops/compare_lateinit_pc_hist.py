import sys,base64,struct,bisect,collections
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th

def load_syms(path='/home/etcim/cva6-remote-runs/payload-fasttime/payload_kernel.bin'):
    b=open(path,'rb').read();num=struct.unpack_from('<Q',b,0xc00368)[0];names=[];pos=0xc00370
    for i in range(num):
        n=b[pos];raw=b[pos+1:pos+1+n].decode('ascii');pos+=1+n;names.append(raw)
    offs=struct.unpack_from('<'+str(num)+'i',b,0xc9b080);base=struct.unpack_from('<Q',b,0xcb8a58)[0]
    return sorted((base+off,name[1:]) for name,off in zip(names,offs))
syms=load_syms();ad=[x[0] for x in syms]
def sym(pc):
 i=bisect.bisect_right(ad,pc)-1;return syms[i][1] if i>=0 else '?'
remote=r'''
import sqlite3,collections
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite');cur=con.cursor()
for tag,start,end in [('prior',1348971777,1425423532),('canon',1347900000,1362000000)]:
 qtag='hyp8-osbi-scalar-r127m' if tag=='prior' else 'hyp8-bootwitness-camref-canonical2500r'
 row=cur.execute('select id from run where tag=? order by id desc limit 1',(qtag,)).fetchone();rid=row[0]
 c=collections.Counter()
 for (pc,) in cur.execute('select pc from pc_sample where run_id=? and cycle>=? and cycle<?',(rid,start,end)):
  try:c[int(pc,16) if isinstance(pc,str) else int(pc)]+=1
  except Exception: pass
 print('WINDOW',tag,'samples',sum(c.values()))
 for pc,n in c.most_common(80): print(n,hex(pc))
'''
enc=base64.b64encode(remote.encode()).decode();r=th.Remote(th.HOST);r.start_master();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=25);r.close()
curtag=None;counts={}
for line in p.stdout.splitlines():
 if line.startswith('WINDOW'):
  parts=line.split();curtag=parts[1];counts[curtag]=collections.Counter()
 elif curtag and line and line[0].isdigit():
  try:n,h=line.split();counts[curtag][int(h,16)]+=int(n)
  except Exception:pass
for tag in ['prior','canon']:
 hs=collections.Counter()
 for pc,n in counts.get(tag,{}).items():hs[sym(pc)]+=n
 print(tag,'top symbols')
 for s,n in hs.most_common(25):print(n,s)
