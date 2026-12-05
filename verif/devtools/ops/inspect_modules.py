import sys
sys.path.insert(0,'/opt/testharness/runs/hyp8-net-netboot45-f14storeop-pgo-build/output/source/verif/net')
from pathlib import Path
import patch_netprobe_initramfs as pn
p=Path('/opt/testharness/runs/hyp8-net-coherent-firmware2/output/inputs/linux-payload.bin').read_bytes()
o,c,raw=pn.find_initramfs(p);es,_=pn.parse_newc(raw)
for f,n,d in es:
 if 'modules.builtin' in n:
  print('ENTRY',n,'len',len(d),'nul',d.count(bytes([0])),'nl',d.count(b'\n'))
  print('virtio?',b'virtio' in d,'mmio?',b'virtio_mmio' in d,'virtio_pci?',b'virtio_pci' in d)
  idx=d.find(b'virtio')
  if idx>=0: print('context',repr(d[max(0,idx-80):idx+220]))
