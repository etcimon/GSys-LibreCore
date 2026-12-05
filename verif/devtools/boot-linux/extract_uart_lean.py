import os
for tag in ['hyp8-net-netboot8-linuxboot-lean','hyp8-net-netboot8-linuxboot','hyp8-net-netboot4-linuxboot']:
 p=f'/opt/testharness/runs/{tag}/output/run-hyp8.log'
 print('TAG',tag)
 if not os.path.exists(p): print('missing'); continue
 data=open(p,'rb').read(); out=[]
 for line in data.splitlines():
  q=line.find(b'[uart] ')
  if q>=0 and line[q+7:q+8]: out.append(line[q+7:q+8])
 s=b''.join(out).decode(errors='replace'); low=s.lower()
 print('logbytes',len(data),'uartchars',len(s),'virtio',low.find('virtio'),'eth0',low.find('eth0'),'panic',low.find('panic'),'tail',repr(s[-300:]))
