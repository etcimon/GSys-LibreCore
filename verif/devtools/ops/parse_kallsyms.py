import struct,bisect,sys
p='/home/etcim/cva6-remote-runs/payload-fasttime/payload_kernel.bin'
b=open(p,'rb').read()
num=struct.unpack_from('<Q',b,0xc00368)[0]
assert num==30326,num
# names: length-prefixed type+name stream
names=[]; pos=0xc00370
for i in range(num):
 n=b[pos]; raw=b[pos+1:pos+1+n].decode('ascii'); pos+=1+n; names.append(raw)
# offsets table located after markers, empirically aligned at 0xc9b080
offpos=0xc9b080
base=struct.unpack_from('<Q',b,0xcb8a58)[0]
offs=struct.unpack_from('<'+str(num)+'i',b,offpos)  # signed relative offsets
syms=[]
for name,off in zip(names,offs):
 typ=name[0]; nm=name[1:]
 syms.append((base+off,typ,nm))
syms.sort()
addrs=[x[0] for x in syms]
print('num',num,'base',hex(base),'first',[(hex(a),t,n) for a,t,n in syms[:8]])
print('last',[(hex(a),t,n) for a,t,n in syms[-5:]])
def lookup(pc):
 i=bisect.bisect_right(addrs,pc)-1
 if i<0: return None
 a,t,n=syms[i]
 return a,t,n,pc-a
for x in sys.argv[1:]:
 pc=int(x,16) if x.startswith('0x') else int('ffffffff'+x,16) if len(x)<=8 else int(x,16)
 r=lookup(pc)
 print(hex(pc), hex(r[0]),r[1],r[2],'+',hex(r[3]) if r else 'none')
if len(sys.argv)==1:
 for pc in [0xffffffff802c087c,0xffffffff802c2924,0xffffffff8036128a,0xffffffff803611a2,0xffffffff80361314,0xffffffff80361962,0xffffffff80657bfe,0xffffffff80142868,0xffffffff804ab014,0xffffffff804ab134,0xffffffff802be02c,0xffffffff802c10fe]:
  r=lookup(pc); print(hex(pc),hex(r[0]),r[1],r[2],'+',hex(r[3]))
