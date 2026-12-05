import struct
p='/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf'
d=open(p,'rb').read()
end='<' if d[5]==1 else '>'
shoff=struct.unpack(end+'Q', d[0x28:0x30])[0]
shentsize=struct.unpack(end+'H', d[0x3a:0x3c])[0]
shnum=struct.unpack(end+'H', d[0x3c:0x3e])[0]
secs=[]
for i in range(shnum):
    b=d[shoff+i*shentsize:shoff+(i+1)*shentsize]
    name,typ,flags,addr,off,size,link,info,align,entsz=struct.unpack(end+'IIQQQQIIQQ', b[:64])
    secs.append(dict(addr=addr,off=off,size=size,type=typ,link=link,entsz=entsz))
symtab=[s for s in secs if s['type']==2][0]
strtab=secs[symtab['link']]
def zstr(off):
    e=d.index(b'\x00',off)
    return d[off:e].decode(errors='replace')
syms=[]
for i in range(symtab['size']//symtab['entsz']):
    b=d[symtab['off']+i*symtab['entsz']:symtab['off']+(i+1)*symtab['entsz']]
    nm,info,other,shndx,val,sz=struct.unpack(end+'IBBHQQ', b[:24])
    if val: syms.append((val,zstr(strtab['off']+nm)))
syms.sort()
for t in [0x80010e6e,0x80010de4,0x80008e34,0x80008d94,0x80005daa,0x80009fd6,0x80010e6a]:
    best=None
    for v,nm in syms:
        if v<=t and (not best or v>best[0]): best=(v,nm)
    print(hex(t),'->',best[1] if best else '?','(+%x)'%(t-best[0]) if best else '')
