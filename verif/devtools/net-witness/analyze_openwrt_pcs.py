import sys,re,bisect,collections,struct
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1] if len(sys.argv)>1 else 'hyp8-bootwitness-camref-openwrt64sbi'
def syms():
 b=open('/home/etcim/cva6-remote-runs/openwrt-norand/Image/Image-openwrt-norand-product','rb').read();num=struct.unpack_from('<Q',b,0xe00368)[0];names=[];pos=0xe00370
 for i in range(num):
  n=b[pos];raw=b[pos+1:pos+1+n].decode();pos+=1+n;names.append(raw)
 base=0xffffffff80002000;offs=struct.unpack_from('<'+str(num)+'i',b,0xe9b030);out=[]
 for name,off in zip(names,offs):out.append((base+off,name[1:]))
 return sorted(out)
S=syms();A=[x[0] for x in S]
def lookup(pc):
 i=bisect.bisect_right(A,pc)-1
 return (S[i][1],pc-S[i][0]) if i>=0 else ('?',pc)
r=th.Remote(th.HOST);r.start_master();p=r.run('cat /opt/testharness/runs/'+TAG+'/output/run-hyp8.log',capture=True,check=False,timeout=30);r.close()
rows=[]
for line in p.stdout.splitlines():
 m=re.search(r'cyc=(\d+) hart=0 retired=\d+ last_pc=([0-9a-f]+)',line)
 if m:rows.append((int(m.group(1)),int(m.group(2),16)))
print('rows',len(rows),'last',rows[-1] if rows else None)
for start in [40_000_000,42_000_000,44_000_000]:
 sel=[(c,pc) for c,pc in rows if c>=start];hc=collections.Counter(pc for c,pc in sel);hs=collections.Counter()
 for pc,n in hc.items():s,o=lookup(pc);hs[(s,pc&~0xfff)]+=n
 print('WINDOW',start,'samples',len(sel))
 for (s,pg),n in hs.most_common(12):print(n,hex(pg),s)
