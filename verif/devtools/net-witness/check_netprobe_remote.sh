python3 - <<'PYREMOTE'
import re, os
for tag in ['hyp8-net-netboot10-netprobe','hyp8-net-netboot10-linuxboot','hyp8-net-netboot9-linuxboot','hyp8-net-netboot4-linuxboot']:
 p=f'/opt/testharness/runs/{tag}/output/run-hyp8.log'
 print('TAG',tag)
 if not os.path.exists(p): print('missing'); continue
 d=open(p,'rb').read()
 s=b''.join(m.group(1) for m in re.finditer(rb'\[uart\] (.)',d,re.S)).decode(errors='replace')
 low=s.lower()
 print('chars',len(s),'virtio',low.find('virtio'),'randommac',low.find('random mac'),'eth0',low.find('eth0'),'login',low.find('login:'),'panic',low.find('panic'))
 print(s[-700:])
PYREMOTE
