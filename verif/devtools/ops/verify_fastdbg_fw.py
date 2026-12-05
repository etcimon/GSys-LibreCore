import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
import struct,subprocess,tempfile
p0=Path('/opt/testharness/runs/fw1cpu-openwrt-fastdbg/output/fw_payload.elf')
b=p0.read_bytes();o=b.find(bytes.fromhex('d00dfeed'));tot=struct.unpack('>I',b[o+4:o+8])[0]
with tempfile.TemporaryDirectory() as td:
 p=Path(td)/'x.dtb';p.write_bytes(b[o:o+tot])
 print('bootargs',subprocess.run(['fdtget','-t','s',str(p),'/chosen','bootargs'],capture_output=True,text=True).stdout.strip())
 print('timebase-hex',subprocess.run(['fdtget','-t','x',str(p),'/cpus','timebase-frequency'],capture_output=True,text=True).stdout.strip())
for name,va in [('u32',0xffffffff8036138a),('u64',0xffffffff803614a0),('vc_lines',0xffffffff8081b8f0)]:
 f=0x26000+(va-0xffffffff80000000);print(name,hex(f),b[f:f+8].hex())
print('sha256',__import__('hashlib').sha256(b).hexdigest())
'''
p=r.run('echo '+base64.b64encode(remote.encode()).decode()+' | base64 -d | python3',capture=True,check=False,timeout=15)
print(p.stdout);print(p.stderr[-200:]);r.close()
