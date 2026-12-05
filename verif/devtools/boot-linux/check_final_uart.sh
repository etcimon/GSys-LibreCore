python3 - <<'PY'
import re, os
for tag in ['hyp8-net-netboot5-linuxboot','hyp8-net-netboot6-linuxboot']:
 path=f'/opt/testharness/runs/{tag}/output/run-hyp8.log'
 print('TAG',tag)
 if not os.path.exists(path): print('missing'); continue
 data=open(path,'rb').read()
 out=[m.group(1) for m in re.finditer(rb'\[uart\] (.)',data,re.DOTALL)]
 s=b''.join(out).decode(errors='replace')
 print('logbytes',len(data),'uartchars',len(s),'lines',s.count('\n'))
 print('virtio',s.lower().find('virtio'),'linuxver',s.find('Linux version'),'openwrt',s.lower().find('openwrt'))
 print('TAIL'); print(s[-1200:])
PY
