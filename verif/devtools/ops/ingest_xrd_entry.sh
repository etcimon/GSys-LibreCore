python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-openwrtinitxrd64-800 2>&1 | tail -2
python3 - <<'PY'
import struct,bisect
b=open('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zrone','rb').read();numpos=0xe00368
num=struct.unpack_from('<Q',b,numpos)[0];pos=numpos+8;names=[]
for i in range(num):
 n=b[pos];names.append(b[pos+1:pos+1+n].decode());pos+=1+n
mark=(pos+7)&~7;nm=(num+255)//256;offpos=(mark+nm*4+7)&~7;basepos=(offpos+num*4+7)&~7
base=struct.unpack_from('<Q',b,basepos)[0];offs=struct.unpack_from('<'+str(num)+'i',b,offpos)
sy=sorted((base+o,n[1:]) for n,o in zip(names,offs));aa=[x[0] for x in sy]
for pc in [0xffffffff8065785c]:
 i=bisect.bisect_right(aa,pc)-1;print('pc',hex(pc),sy[i][1],hex(pc-sy[i][0]))
PY
