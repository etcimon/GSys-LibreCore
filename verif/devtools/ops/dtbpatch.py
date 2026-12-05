import struct, base64, sys, os
dtb_b64=os.environ['DTB_B64']
newdtb=base64.b64decode(dtb_b64)
src='/opt/testharness/runs/localmc-stage/output/fw_payload.elf'
dst='/opt/testharness/runs/localmc-stage/output/fw_payload_1cpu.elf'
d=bytearray(open(src,'rb').read())
end='<' if d[5]==1 else '>'
shoff=struct.unpack(end+'Q', bytes(d[0x28:0x30]))[0]
shentsize=struct.unpack(end+'H', bytes(d[0x3a:0x3c]))[0]
shnum=struct.unpack(end+'H', bytes(d[0x3c:0x3e]))[0]
target=0x8001e000
patched=False
for i in range(shnum):
    b=d[shoff+i*shentsize:shoff+(i+1)*shentsize]
    name,typ,flags,addr,off,size,link,info,align,entsz=struct.unpack(end+'IIQQQQIIQQ', bytes(b[:64]))
    if typ==1 and addr<=target<addr+size:
        o=off+(target-addr)
        # overwrite dtb, zero-pad the old totalsize region (0x197d)
        d[o:o+len(newdtb)]=newdtb
        for j in range(len(newdtb), 0x197d):
            d[o+j]=0
        patched=True
        print('patched at file offset', hex(o), 'newlen', len(newdtb))
        break
assert patched, 'no section found'
open(dst,'wb').write(bytes(d))
import hashlib
print('sha256', hashlib.sha256(bytes(d)).hexdigest()[:16], 'written', dst)
