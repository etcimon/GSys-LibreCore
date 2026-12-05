import struct,string
p='/home/etcim/cva6-remote-runs/openwrt-norand/Image/Image-openwrt-norand-product'
b=open(p,'rb').read(); needle=struct.pack('<Q',30326)
print('size',len(b),'occurrences',b.count(needle))
for pos in range(len(b)-8):
 if b[pos:pos+8]!=needle:continue
 start=pos+8; q=start; ok=0; bad=0; first=[]
 try:
  for i in range(30326):
   n=b[q];raw=b[q+1:q+1+n]
   if not n or n>80 or not all(32<=c<127 for c in raw):bad+=1;break
   if i<5:first.append(raw.decode())
   q+=1+n;ok+=1
 except Exception:pass
 print(hex(pos),'ok',ok,'bad',bad,'end',hex(q),'first',first)
 if ok>30000:break
