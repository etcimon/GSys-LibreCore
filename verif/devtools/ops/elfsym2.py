import struct
p='/opt/testharness/runs/localmc-stage/output/fw_payload.elf'
d=open(p,'rb').read()
end='<' if d[5]==1 else '>'
shoff=struct.unpack(end+'Q', d[0x28:0x30])[0]
shentsize=struct.unpack(end+'H', d[0x3a:0x3c])[0]
shnum=struct.unpack(end+'H', d[0x3c:0x3e])[0]
secs=[]
for i in range(shnum):
    b=d[shoff+i*shentsize:shoff+(i+1)*shentsize]
    name,typ,flags,addr,off,size,link,info,align,entsz=struct.unpack(end+'IIQQQQIIQQ', b[:64])
    secs.append(dict(name=name,type=typ,addr=addr,off=off,size=size,link=link,entsz=entsz))
symtab=[s for s in secs if s['type']==2][0]
strtab=secs[symtab['link']]
def zstr(off):
    e=d.index(b'\x00',off)
    return d[off:e].decode(errors='replace')
syms=[]
for i in range(symtab['size']//symtab['entsz']):
    b=d[symtab['off']+i*symtab['entsz']:symtab['off']+(i+1)*symtab['entsz']]
    nm,info,other,shndx,val,sz=struct.unpack(end+'IBBHQQ', b[:24])
    if val: syms.append((val,nm,sz,zstr(strtab['off']+nm)))
syms.sort()
targets=[0x8000738e,0x80018660,0x80012878,0x80012e3a,0x80012f58,0x80012898,0x800129d4]
for t in targets:
    best=None
    for v,nm,sz,n in syms:
        if v<=t and (not best or v>best[0]): best=(v,n)
    print(hex(t),'->',best[1] if best else '?','(+%x)'%(t-best[0]) if best else '')
# scan-function neighborhood: what calls fdt_offset_ptr - find fdt scan api symbols
for v,nm,sz,n in syms:
    if 'fdt_' in n and any(k in n for k in ['next_node','node_offset','subnode','path_offset','first_prop','next_prop','get_prop']):
        print('fdtsym %x %s'%(v,n))
