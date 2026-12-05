python3 - <<'PYEOF'

import struct
p='/opt/testharness/runs/fw1cpu-openwrt-blshzmini64safe/output/fw_payload.elf'
pc=0xffffffff80037730
b=open(p,'rb').read()
if b[:4]!=b'\x7fELF': print('not elf');raise SystemExit
is64=b[4]==2; le=b[5]==1
end='<' if le else '>'
if not is64: print('not 64');raise SystemExit
# elf64 hdr: e_shoff at 0x28 q, e_shentsize 0x3a H, e_shnum 0x3c H, e_shstrndx 0x3e H
shoff=struct.unpack_from(end+'Q',b,0x28)[0]
shentsize=struct.unpack_from(end+'H',b,0x3a)[0]
shnum=struct.unpack_from(end+'H',b,0x3c)[0]
shstrndx=struct.unpack_from(end+'H',b,0x3e)[0]
secs=[]
for i in range(shnum):
 off=shoff+i*shentsize
 vals=struct.unpack_from(end+'IIQQQQIIQQ',b,off)
 secs.append(dict(nameoff=vals[0],type=vals[1],flags=vals[2],addr=vals[3],off=vals[4],size=vals[5],link=vals[6],info=vals[7],align=vals[8],entsize=vals[9]))
def cstr(blob,off):
 j=blob.find(b'\0',off)
 return blob[off:j].decode('utf-8','replace')
shstr=secs[shstrndx]
names=b[shstr['off']:shstr['off']+shstr['size']]
for s in secs:s['name']=cstr(names,s['nameoff'])
print('sections',[(s['name'],hex(s['addr'])) for s in secs if s['type']==2])
syms=[]
for s in secs:
 if s['type']!=2: continue
 strsec=secs[s['link']]
 strb=b[strsec['off']:strsec['off']+strsec['size']]
 n=s['size']//s['entsize']
 for j in range(n):
  off=s['off']+j*s['entsize']
  noff,info,other,shndx,val,sz=struct.unpack_from(end+'IBBHQQ',b,off)
  if val:
   syms.append((val,sz,cstr(strb,noff)))
inside=[x for x in syms if x[0]<=pc and (not x[1] or pc<x[0]+x[1])]
print('pc',hex(pc),'syms',len(syms),'inside')
for x in sorted(inside,reverse=True)[:10]:print(hex(x[0]),x[1],x[2])
print('nearest')
for x in sorted([x for x in syms if x[0]<=pc],reverse=True)[:10]:print(hex(x[0]),hex(pc-x[0]),x[2],x[1])

PYEOF
