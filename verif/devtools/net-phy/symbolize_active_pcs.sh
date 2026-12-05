python3 - <<'PY'
import struct,bisect
b=open('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zrone','rb').read();numpos=0xe00368
num=struct.unpack_from('<Q',b,numpos)[0];pos=numpos+8;names=[]
for i in range(num):
 n=b[pos];names.append(b[pos+1:pos+1+n].decode('ascii'));pos+=1+n
mark=(pos+7)&~7;nm=(num+255)//256;offpos=(mark+nm*4+7)&~7;basepos=(offpos+num*4+7)&~7
base=struct.unpack_from('<Q',b,basepos)[0];offs=struct.unpack_from('<'+str(num)+'i',b,offpos)
sy=sorted((base+off,name[1:]) for name,off in zip(names,offs));add=[x[0] for x in sy]
def lookup(pc):
 i=bisect.bisect_right(add,pc)-1
 if i<0:return '?'
 a,n=sy[i];return n+'+'+hex(pc-a)
for tag,pcs in [('canonical',[0xffffffff8027fd42,0xffffffff8027f708,0xffffffff80657e70,0xffffffff80287fb0]),('storamic',[0xffffffff802c0bcc,0xffffffff802c28f0,0xffffffff802c1ca4,0xffffffff802bde74])]:
 print(tag)
 for pc in pcs: print(hex(pc),lookup(pc))
PY
