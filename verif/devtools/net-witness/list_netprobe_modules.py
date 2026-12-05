import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 r.run('mkdir -p /tmp/netprobe-inspect/verif/net',capture=True,check=False,timeout=10)
 r.push(Path('/mnt/e/cva6/verif/net/patch_netprobe_initramfs.py'),'/tmp/netprobe-inspect/verif/net/patch_netprobe_initramfs.py')
 cmd=r'''cd /tmp/netprobe-inspect && python3 - <<'EOF'
import sys
sys.path.insert(0,'verif/net')
import patch_netprobe_initramfs as p
b=open('/opt/testharness/runs/hyp8-net-coherent-firmware2/output/inputs/linux-payload.bin','rb').read()
o,c,raw=p.find_initramfs(b); entries,tr=p.parse_newc(raw)
names=[n for f,n,d in entries]
by={n:d for f,n,d in entries}
for key in ['lib/modules/6.6.93/modules.builtin','lib/modules/6.6.93/modules.builtin.modinfo']:
 print('FILE',key)
 data=by.get(key,b'')
 print(data.decode(errors='ignore')[:4000])
 print('virtio_in_file',b'virtio' in data,'net_in_file',b'virtio_net' in data)
EOF'''
 x=r.run(cmd,capture=True,check=False,timeout=10)
 print(x.stdout[-5000:]); print('err',x.stderr[-300:])
finally:r.close()
