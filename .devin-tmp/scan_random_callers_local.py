import struct,bisect,collections
b=open('/home/etcim/cva6-remote-runs/payload-fasttime/payload_kernel.bin','rb').read()
# parse kallsyms
num=struct.unpack_from('<Q',b,0xc00368)[0]; names=[];pos=0xc00370
for i in range(num):
 n=b[pos];names.append(b[pos+1:pos+1+n].decode());pos+=1+n
base=struct.unpack_from('<Q',b,0xcb8a58)[0];offs=struct.unpack_from('<'+str(num)+'i',b,0xc9b080)
syms=sorted((base+o,n[0],n[1:]) for n,o in zip(names,offs));addrs=[x[0] for x in syms]
def lookup(pc):
 i=bisect.bisect_right(addrs,pc)-1
 if i<0:return '?'
 a,t,n=syms[i];return n+'+'+hex(pc-a)
# scan executable text only roughly first 12MB for jal targets in random region
out=collections.defaultdict(list)
baseva=0xffffffff80000000
for j in range(0,0xc00000-4,2):
 w=int.from_bytes(b[j:j+4],'little')
 if (w&0x7f)!=0x6f:continue
 imm=((w>>31)&1)<<20|((w>>12)&0xff)<<12|((w>>20)&1)<<11|((w>>21)&0x3ff)<<1
 if imm&(1<<20):imm-=1<<21
 pc=baseva+j;tgt=(pc+imm)&0xffffffffffffffff
 if 0xffffffff80360c00<=tgt<0xffffffff80363000:
  out[tgt].append(pc)
for tgt,srcs in sorted(out.items()):
 print(hex(tgt),lookup(tgt),'callers',len(srcs))
 for pc in srcs[:30]:print(' ',hex(pc),lookup(pc))
