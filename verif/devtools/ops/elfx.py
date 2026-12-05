import struct, base64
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
    secs.append(dict(addr=addr,off=off,size=size,type=typ))
def rd(vaddr, n):
    for s in secs:
        if s['type']==1 and s['addr']<=vaddr<s['addr']+s['size']:
            o=s['off']+(vaddr-s['addr'])
            return d[o:o+n]
    return b''
# fw_platform_init region: sym at? use earlier: 0x8000738e is +136 into fw_platform_init => base ~0x80007258
# extract 0x80007258..0x80007500 (loop region)
out=rd(0x80007258, 0x300)
print('fw_platform_init bytes:')
print(base64.b64encode(out).decode())
# fdt_check_imsic_mlevel at 0x80018660 — extract 0x200
out2=rd(0x80018660, 0x200)
print('imsic bytes:')
print(base64.b64encode(out2).decode())
