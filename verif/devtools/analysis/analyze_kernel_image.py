from pathlib import Path
img=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio-skipfree').read_bytes()
end=0x82fdc0
best=[]
i=end-131072
while i<end-8:
    if img[i]==0:
        j=i
        while j<end and img[j]==0:
            j+=1
        if j-i>=16:
            best.append((j-i,hex(i),hex(j),i%16))
        i=j
    else:
        i+=1
print('zero-runs',best[-30:])
print('tailnonzero',img[end-64:end].hex())
# inspect the weak no-op candidates and first bytes around einittext
for name,off in [('arch_post',0x800696),('thread_stack',0x8006a2),('poking',0x8006ae),('endminus32',end-32)]:
    print(name,hex(off),img[off:off+32].hex())
