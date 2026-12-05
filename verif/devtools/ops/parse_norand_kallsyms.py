import struct,bisect,sys
p='/home/etcim/cva6-remote-runs/openwrt-norand/Image/Image-openwrt-norand-product'
b=open(p,'rb').read()
num=struct.unpack_from('<Q',b,0xe00368)[0]
assert num==30323,num
names=[];pos=0xe00370
for i in range(num):
 n=b[pos];raw=b[pos+1:pos+1+n].decode('ascii');pos+=1+n;names.append(raw)
offpos=0xe9b030
base=0xffffffff80002000
offs=struct.unpack_from('<'+str(num)+'i',b,offpos)
syms=[]
for name,off in zip(names,offs):syms.append((base+off,name[0],name[1:]))
syms.sort();addrs=[x[0] for x in syms]
def lookup(pc):
 i=bisect.bisect_right(addrs,pc)-1
 if i<0:return None
 a,t,n=syms[i];return a,t,n,pc-a
for x in sys.argv[1:]:
 pc=int(x,16);r=lookup(pc)
 print(hex(pc),hex(r[0]),r[1],r[2],'+',hex(r[3]) if r else 'none')
if len(sys.argv)==1:
 print('num',num,'first',[(hex(a),n) for a,t,n in syms[:5]],'last',hex(syms[-1][0]))
 for pc in [0xffffffff802c087c,0xffffffff8036128a,0xffffffff80657bfe]:
  r=lookup(pc);print(hex(pc),hex(r[0]),r[1],r[2],'+',hex(r[3]))
