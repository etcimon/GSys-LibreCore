import struct,sys
p='/opt/testharness/runs/localmc-stage/output/fw_payload.elf'
d=open(p,'rb').read()
assert d[:4]==b'\x7fELF'
is64=d[4]==2
end='<' if d[5]==1 else '>'
# section header offset
shoff=struct.unpack(end+'Q', d[0x28:0x30])[0]
shentsize=struct.unpack(end+'H', d[0x3a:0x3c])[0]
shnum=struct.unpack(end+'H', d[0x3c:0x3e])[0]
shstrndx=struct.unpack(end+'H', d[0x3e:0x40])[0]
secs=[]
for i in range(shnum):
    b=d[shoff+i*shentsize:shoff+(i+1)*shentsize]
    name,typ,flags,addr,off,size,link,info,align,entsz=struct.unpack(end+'IIQQQQIIQQ', b[:64])
    secs.append(dict(name=name,type=typ,addr=addr,off=off,size=size,link=link,entsz=entsz))
symtab=None
for s in secs:
    if s['type']==2: symtab=s
strtab=secs[symtab['link']]
def zstr(off):
    e=d.index(b'\x00',off)
    return d[off:e].decode(errors='replace')
syms=[]
n=symtab['size']//symtab['entsz']
for i in range(n):
    b=d[symtab['off']+i*symtab['entsz']:symtab['off']+(i+1)*symtab['entsz']]
    nm,info,other,shndx,val,sz=struct.unpack(end+'IBBHQQ', b[:24])
    if val: syms.append((val,zstr(strtab['off']+nm)))
syms.sort()
targets=[0x800049dc,0x80004bec,0x8000af0e,0x8001288c,0x80004b10,0x80012944,0x8001288c]
for t in targets:
    best=None
    for v,nm in syms:
        if v<=t and (not best or v>best[0]): best=(v,nm)
    print(hex(t), '->', best[1] if best else '?', '(+%x)'%(t-best[0]) if best else '')
# also dump the init-sequence landmark symbols
for v,nm in syms:
    if any(k in nm for k in ['sbi_irqchip','sbi_ipi','sbi_timer_init','sbi_tlb','domain_final','sanitize_domain','sbi_ecall_init','init_coldboot','fdt_irqchip','fdt_ipi','fdt_timer']):
        print('sym %x %s'%(v,nm))
