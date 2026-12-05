import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import struct
for name,pid,base0 in [('mini',1178074,0x76385c286000),('xrdl7',1569250,0x7b1aecb87000)]:
 mem=base0+0xb470
 off=0x41730
 with open(f'/proc/{pid}/mem','rb',buffering=0) as f:
  f.seek(mem+off);b=f.read(64)
 print(name,'tohost_window',b.hex(),'q0',hex(struct.unpack('<Q',b[:8])[0]))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|sudo -n python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
