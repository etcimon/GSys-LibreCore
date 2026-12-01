import sys,re,bisect,collections,struct
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
# Reuse the kallsyms extraction approach validated for the canonical OpenWrt payload.
def load_syms(path='/home/etcim/cva6-remote-runs/payload-fasttime/payload_kernel.bin'):
    b=open(path,'rb').read();num=struct.unpack_from('<Q',b,0xc00368)[0];names=[];pos=0xc00370
    for i in range(num):
        n=b[pos];raw=b[pos+1:pos+1+n].decode('ascii');pos+=1+n;names.append(raw)
    offpos=0xc9b080;base=struct.unpack_from('<Q',b,0xcb8a58)[0];offs=struct.unpack_from('<'+str(num)+'i',b,offpos)
    syms=sorted((base+off,name[1:]) for name,off in zip(names,offs));return syms
def symfor(syms,pc):
    addrs=[x[0] for x in syms];i=bisect.bisect_right(addrs,pc)-1
    return (syms[i][1],pc-syms[i][0]) if i>=0 else ('?',pc)
r=th.Remote(th.HOST);r.start_master();p=r.run('cat /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/run-hyp8.log 2>/dev/null',capture=True,check=False,timeout=30);r.close()
rows=[]
for line in p.stdout.splitlines():
 m=re.search(r'cyc=(\d+) hart=0 retired=\d+ last_pc=([0-9a-f]+)',line)
 if m:rows.append((int(m.group(1)),int(m.group(2),16)))
print('rows',len(rows),'last',rows[-1] if rows else None)
syms=load_syms()
for start in [200_000_000,220_000_000,225_000_000,228_000_000,230_000_000]:
 sel=[(c,pc) for c,pc in rows if c>=start];hc=collections.Counter(pc for c,pc in sel);hs=collections.Counter()
 for pc,n in hc.items():s,off=symfor(syms,pc);hs[s]+=n
 print('WINDOW',start,'samples',len(sel),'top_symbols',hs.most_common(10))
 print(' exact',[(hex(pc),symfor(syms,pc),n) for pc,n in hc.most_common(6)])
