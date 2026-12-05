from pathlib import Path
b=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio-skipfree').read_bytes()
numoff=0xe00368; n=30323
for elemsz in (4,8):
 print('ELEM',elemsz)
 best=[]
 for back in range(0,97):
  end=numoff-back
  start=end-n*elemsz
  if start<0: continue
  vals=[int.from_bytes(b[start+i*elemsz:start+(i+1)*elemsz],'little',signed=True) for i in range(n)]
  mono=sum(1 for a,c in zip(vals,vals[1:]) if c>=a)
  zeros=sum(1 for x in vals if x==0)
  neg=sum(1 for x in vals if x<0)
  score=mono/n
  best.append((score,back,start,vals[:5],vals[-5:],zeros,neg))
 best.sort(reverse=True)
 for score,back,start,first,last,zeros,neg in best[:8]:
  print('back',back,'start',hex(start),'score',round(score,4),'zeros',zeros,'neg',neg,'first',[hex(x&0xffffffffffffffff) for x in first],'last',[hex(x&0xffffffffffffffff) for x in last])
