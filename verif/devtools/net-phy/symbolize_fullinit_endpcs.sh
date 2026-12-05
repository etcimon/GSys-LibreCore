python3 - <<'PY'
import struct,bisect
b=open('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zrone','rb').read();numpos=0xe00368
num=struct.unpack_from('<Q',b,numpos)[0];pos=numpos+8;names=[]
for i in range(num):
 n=b[pos];raw=b[pos+1:pos+1+n].decode('ascii');pos+=1+n;names.append(raw)
mark=(pos+7)&~7;nm=(num+255)//256;offpos=(mark+nm*4+7)&~7;basepos=(offpos+num*4+7)&~7
base=struct.unpack_from('<Q',b,basepos)[0];offs=struct.unpack_from('<'+str(num)+'i',b,offpos)
sy=sorted((base+off,name[1:]) for name,off in zip(names,offs));add=[x[0] for x in sy]
def lookup(pc):
 i=bisect.bisect_right(add,pc)-1
 if i<0:return '?'
 a,n=sy[i];return n+'+'+hex(pc-a)
pcs=[0xffffffff802cf990,0xffffffff802cf814,0xffffffff802bc7dc,0xffffffff80039752,0xffffffff8006a9d6,0xffffffff80153812,0xffffffff80190876,0xffffffff8065f7ac,0xffffffff80656c64,0xffffffff80657860,0xffffffff80657866]
for pc in pcs:print(hex(pc),lookup(pc))
PY
