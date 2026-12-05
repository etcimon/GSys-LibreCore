import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1] if len(sys.argv)>1 else 'fw1cpu-openwrt-fastuartdbg'
r=th.Remote(th.HOST);r.start_master()
remote='''
from pathlib import Path
import struct,subprocess,tempfile
b=Path('/opt/testharness/runs/'+'''+repr(TAG)+'''+'/output/fw_payload.elf').read_bytes();o=b.find(bytes.fromhex('d00dfeed'));tot=struct.unpack('>I',b[o+4:o+8])[0]
with tempfile.TemporaryDirectory() as td:
 p=Path(td)/'x.dtb';p.write_bytes(b[o:o+tot]);print(subprocess.run(['dtc','-I','dtb','-O','dts',str(p)],capture_output=True,text=True).stdout)
'''
p=r.run('echo '+base64.b64encode(remote.encode()).decode()+' | base64 -d | python3',capture=True,check=False,timeout=15)
print(p.stdout);r.close()
