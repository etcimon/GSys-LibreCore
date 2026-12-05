import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
import os,re
print('launch log:')
try: print(open('/opt/testharness/runs/netprobe2-launch.log').read()[-1000:])
except Exception as e: print(e)
for tag in ['hyp8-net-netboot10-netprobe2','hyp8-net-netboot10-netprobe']:
 p=f'/opt/testharness/runs/{tag}/output/run-hyp8.log'
 print('TAG',tag)
 if not os.path.exists(p): print('missing'); continue
 d=open(p,'rb').read()
 s=b''.join(m.group(1) for m in re.finditer(rb'\[uart\] (.)',d,re.S)).decode(errors='replace')
 low=s.lower()
 print('chars',len(s),'virtio',low.find('virtio'),'randommac',low.find('random mac'),'eth0',low.find('eth0'),'login',low.find('login:'),'panic',low.find('panic'),'rootfs',low.find('rootfs'))
 print('lastcyc', re.findall(rb'\[cycprog\].*cyc=(\d+)',d)[-1:] )
 print(s[-800:])
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);print(p.stderr);r.close()
