import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
import struct,subprocess,tempfile,re
for tag in ['fw1cpu-openwrt-zerorand64sbi4mup','fw1cpu-openwrt-norand64sbi1mup']:
 b=Path('/opt/testharness/runs/'+tag+'/output/fw_payload.elf').read_bytes();o=b.find(bytes.fromhex('d00dfeed'));tot=struct.unpack('>I',b[o+4:o+8])[0]
 with tempfile.TemporaryDirectory() as td:
  p=Path(td)/'x.dtb';p.write_bytes(b[o:o+tot])
  dts=subprocess.run(['dtc','-I','dtb','-O','dts',str(p)],capture_output=True,text=True).stdout
  cpus=len(re.findall(r'cpu@\d+\s*\{',dts));status=re.findall(r'status\s*=\s*"([^"]+)"',dts)
  boot=subprocess.run(['fdtget','-t','s',str(p),'/chosen','bootargs'],capture_output=True,text=True).stdout.strip()
  print(tag,'cpu_nodes',cpus,'statuses',status[:8],'bootargs',boot,'len',len(boot))
'''
p=r.run('echo '+base64.b64encode(remote.encode()).decode()+' | base64 -d | python3',capture=True,check=False,timeout=15)
print(p.stdout);print(p.stderr[-300:]);r.close()
