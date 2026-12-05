import struct, base64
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
    secs.append(dict(addr=addr,off=off,size=size,type=typ))
def rd(vaddr,n):
    for s in secs:
        if s['type']==1 and s['addr']<=vaddr<s['addr']+s['size']:
            o=s['off']+(vaddr-s['addr'])
            return d[o:o+n]
    return b''
# kernel pcs observed (phys = va - 0xffffffff80000000 + 0x80200000):
# 0xffffffff80001060 -> phys 0x80201060 ; 0xffffffff8063b110 -> 0x8063b110 ; 0xffffffff80657dca -> 0x80657dca
for va,phys in [(0xffffffff80001060,0x80201060),(0xffffffff8063b110,0x8063b110),(0xffffffff80657dca,0x80657dca)]:
    blob=rd(phys-0x40,0x100)
    if blob:
        print('phys=%x data:%s'%(phys-0x40, base64.b64encode(blob).decode()))
