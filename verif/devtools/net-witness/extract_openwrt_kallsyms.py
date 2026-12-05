from pathlib import Path
b=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio-skipfree').read_bytes()
names_off=0xe00370; n=30323; offtab=0xe9b030; base=0xffffffff80002000
pos=names_off; entries=[]
for i in range(n):
 l=b[pos]
 raw=b[pos+1:pos+1+l]
 typ=chr(raw[0]); name=raw[1:].decode('ascii')
 off=int.from_bytes(b[offtab+i*4:offtab+i*4+4],'little')
 entries.append((base+off,typ,name))
 pos += 1+l
print('parsed',len(entries),'end',hex(pos),'first',hex(entries[0][0]),entries[0][2],'last',hex(entries[-1][0]),entries[-1][2])
out=Path('/opt/testharness/v2e-min/openwrt.kallsyms.fixed2')
out.write_text(''.join(f'{a:016x} {t} {n}\n' for a,t,n in entries))
# lookup interesting and recent pcs
pcs=[0xffffffff80657ae4,0xffffffff8063cbc4,0xffffffff801d51ea,0xffffffff80154844,0xffffffff8064b624,0xffffffff801d25c2,0xffffffff801d1b14,0xffffffff80152864,0xffffffff80657b90,0xffffffff8002ea08,0xffffffff8065f870,0xffffffff8008ca36,0xffffffff8011fb1a]
import bisect
addrs=[x[0] for x in entries]
for pc in pcs:
 j=bisect.bisect_right(addrs,pc)-1
 if j>=0:
  a,t,nm=entries[j]
  print(f'PC {pc:x} -> {nm}+0x{pc-a:x} @ {a:x}')
for needle in ['virtio_mmio_init','virtio_net_driver_init','serial8250_init','tty_init','shpcd_init','inet_init','packet_init','pci_slot_init','check_unaligned_access_boot_cpu']:
 for a,t,nm in entries:
  if nm==needle: print('SYM',nm,hex(a)); break
