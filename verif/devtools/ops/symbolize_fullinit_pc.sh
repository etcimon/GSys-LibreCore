python3 - <<'PY'
import struct,bisect
path='/opt/testharness/smt2pkg/Image-openwrt-nohvc-zrone'
pcs=[0xffffffff802cddb8,0xffffffff802cdde0,0xffffffff802cde48,0xffffffff802cddb8]
b=open(path,'rb').read()
for numpos in (0xe00368,0xc00368,0xd00368):
 try:
  num=struct.unpack_from('<Q',b,numpos)[0]
  if not(1000<num<200000): continue
  pos=numpos+8;names=[]
  for i in range(num):
   n=b[pos];raw=b[pos+1:pos+1+n].decode('ascii');pos+=1+n;names.append(raw)
  mark=(pos+7)&~7;nm=(num+255)//256;offpos=(mark+nm*4+7)&~7
  endoff=offpos+num*4;basepos=(endoff+7)&~7;base=struct.unpack_from('<Q',b,basepos)[0]
  offs=struct.unpack_from('<'+str(num)+'i',b,offpos)
  sy=sorted((base+off,name[0],name[1:]) for name,off in zip(names,offs))
  add=[x[0] for x in sy]
  print('table',hex(numpos),'num',num,'base',hex(base),'first',sy[0],'last',sy[-1])
  for pc in pcs:
   i=bisect.bisect_right(add,pc)-1
   if i>=0:
    a,t,n=sy[i];print(hex(pc),n+'+'+hex(pc-a),'type',t)
  break
 except Exception as e: print('fail',hex(numpos),e)
PY
