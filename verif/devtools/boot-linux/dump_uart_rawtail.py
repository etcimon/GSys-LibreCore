import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
b=Path('/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrd64-800/output/uart.txt').read_bytes()
print('len',len(b))
print(repr(b[-1800:]))
for pat in [b'Trying',b'unpack',b'initramfs',b'Freeing',b'initrd']:
 print(pat,[hex(x) for x in [i for i in range(len(b)) if b.startswith(pat,i)][-5:]])
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
