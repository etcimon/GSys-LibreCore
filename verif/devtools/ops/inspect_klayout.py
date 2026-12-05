from pathlib import Path
import struct
b=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio-skipfree').read_bytes()
numoff=0xe00368; n=30323
print('around num',b[numoff-64:numoff+32].hex())
print('num32le',hex(int.from_bytes(b[numoff:numoff+4],'little')),'num64le',hex(int.from_bytes(b[numoff:numoff+8],'little')))
for elemsz in (4,8):
 for basebytes in (0,8):
  end=numoff-basebytes
  start=end-n*elemsz
  vals=[]
  for i in list(range(8))+list(range(n-4,n)):
   vals.append(int.from_bytes(b[start+i*elemsz:start+(i+1)*elemsz],'little',signed=True))
  print('elemsz',elemsz,'basebytes',basebytes,'start',hex(start),'end',hex(end),'first', [hex(x & ((1<<(elemsz*8))-1)) for x in vals[:8]],'last',[hex(x & ((1<<(elemsz*8))-1)) for x in vals[8:]])
  if basebytes:
   print(' baseval',hex(int.from_bytes(b[end:end+8],'little')))
# print 16 words before num
for off in range(numoff-64,numoff+8,4):
 print(hex(off),hex(int.from_bytes(b[off:off+4],'little')))

print('qwords last')
for off in range(numoff-96,numoff,8): print(hex(off),hex(int.from_bytes(b[off:off+8],'little')))
