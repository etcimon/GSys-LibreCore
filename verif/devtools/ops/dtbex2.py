import struct, os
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
target=0x8001e000; n=0x2000
os.makedirs('/opt/testharness/runs/dtb-extract/output', exist_ok=True)
for s in secs:
    if s['type']==1 and s['addr']<=target<s['addr']+s['size']:
        o=s['off']+(target-s['addr'])
        open('/opt/testharness/runs/dtb-extract/output/boot.dtb','wb').write(d[o:o+n])
        print('written', n)
        break
