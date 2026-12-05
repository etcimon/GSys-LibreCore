import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
import struct,subprocess,tempfile
b=Path('/opt/testharness/runs/fw1cpu-openwrt-zerorand64sbi4mup/output/fw_payload.elf').read_bytes();o=b.find(bytes.fromhex('d00dfeed'));tot=struct.unpack('>I',b[o+4:o+8])[0]
with tempfile.TemporaryDirectory() as td:
 p=Path(td)/'x.dtb';p.write_bytes(b[o:o+tot])
 out=subprocess.run(['fdtget','-t','x',str(p),'/chosen','bootargs'],capture_output=True,text=True).stdout.strip().split()
 vals=[int(x,16) for x in out]
 s=subprocess.run(['fdtget','-t','s',str(p),'/chosen','bootargs'],capture_output=True,text=True).stdout.strip()
 print('prop_len',len(vals),'strlen',len(s),'capacity_extra_after_nul',len(vals)-len(s)-1,'zeros',len(vals)-len(s))
 print('tail',vals[len(s):])
'''
p=r.run('echo '+base64.b64encode(remote.encode()).decode()+' | base64 -d | python3',capture=True,check=False,timeout=15)
print(p.stdout);print(p.stderr[-300:]);r.close()
