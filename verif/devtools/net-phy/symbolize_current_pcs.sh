python3 - <<'PY'
import struct,bisect,re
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
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtinitblj12-800']:
 pcs=[]
 try:
  for ln in open('/opt/testharness/runs/'+tag+'/output/run-hyp8.log',errors='replace'):
   m=re.search(r'\[cycprog\].*cyc=(\d+).*last_pc=([0-9a-f]+)',ln)
   if m and int(m.group(2),16)>=0xffffffff80000000:pcs.append((int(m.group(1)),int(m.group(2),16)))
 except:pass
 print(tag)
 seen=[]
 for c,p in pcs[-100:]:
  s=lookup(p)
  if s not in seen:seen.append(s)
 print('recent functions',seen[-15:])
PY
