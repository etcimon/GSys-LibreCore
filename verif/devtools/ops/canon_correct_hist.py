import sys,re,bisect,collections,struct,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th

def load_syms(path='/home/etcim/cva6-remote-runs/payload-fasttime/payload_kernel.bin'):
    b=open(path,'rb').read();num=struct.unpack_from('<Q',b,0xc00368)[0];names=[];pos=0xc00370
    for i in range(num):
        n=b[pos];raw=b[pos+1:pos+1+n].decode('ascii');pos+=1+n;names.append(raw)
    offpos=0xc9b080;base=struct.unpack_from('<Q',b,0xcb8a58)[0];offs=struct.unpack_from('<'+str(num)+'i',b,offpos)
    syms=sorted((base+off,name[1:]) for name,off in zip(names,offs));return syms

def symfor(syms,pc):
    addrs=[x[0] for x in syms];i=bisect.bisect_right(addrs,pc)-1
    return (syms[i][1],pc-syms[i][0]) if i>=0 else ('?',pc)
start=int(sys.argv[1]) if len(sys.argv)>1 else 1230000000
end=int(sys.argv[2]) if len(sys.argv)>2 else 1350000000
top=int(sys.argv[3]) if len(sys.argv)>3 else 25
r=th.Remote(th.HOST);r.start_master()
cmd="cat /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/run-hyp8.log 2>/dev/null"
p=r.run(cmd,capture=True,check=False,timeout=30);r.close()
rows=[]
for line in p.stdout.splitlines():
 m=re.search(r'cyc=(\d+) hart=0 retired=\d+ last_pc=([0-9a-f]+)',line)
 if m:rows.append((int(m.group(1)),int(m.group(2),16)))
syms=load_syms()
sel=[(c,pc) for c,pc in rows if start<=c<end]
hc=collections.Counter(pc for c,pc in sel);hs=collections.Counter()
for pc,n in hc.items():s,off=symfor(syms,pc);hs[s]+=n
print('window',start,end,'samples',len(sel),'last',rows[-1] if rows else None)
print('top_symbols')
for s,n in hs.most_common(top):print(n,s)
print('top_exact')
for pc,n in hc.most_common(top):
 s,off=symfor(syms,pc);print(n,hex(pc),s,hex(off))
