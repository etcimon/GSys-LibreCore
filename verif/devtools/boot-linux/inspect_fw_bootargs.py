import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
import struct,subprocess,tempfile
b=Path('/opt/testharness/runs/fw1cpu-openwrt-zerorand64sbi4mup/output/fw_payload.elf').read_bytes()
o=b.find(bytes.fromhex('d00dfeed'));tot=struct.unpack('>I',b[o+4:o+8])[0]
print('dtb',hex(o),hex(tot),'first-nonzero-after',next((i for i,x in enumerate(b[o+tot:o+tot+512]) if x),None))
print('after',b[o+tot:o+tot+64].hex())
with tempfile.TemporaryDirectory() as td:
 p=Path(td)/'x.dtb';p.write_bytes(b[o:o+tot])
 print('bootargs',subprocess.run(['fdtget','-t','s',str(p),'/chosen','bootargs'],capture_output=True,text=True).stdout.strip())
 print('hex',subprocess.run(['fdtget','-t','x',str(p),'/chosen','bootargs'],capture_output=True,text=True).stdout.strip())
'''
p=r.run('echo '+base64.b64encode(remote.encode()).decode()+' | base64 -d | python3',capture=True,check=False,timeout=15)
print(p.stdout);print(p.stderr[-300:]);r.close()
