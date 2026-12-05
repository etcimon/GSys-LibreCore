import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
from pathlib import Path
import struct,subprocess,tempfile
for fwdir in ['fw1cpu-openwrt-blsh1m','fw1cpu-openwrt-minscan']:
 b=Path('/opt/testharness/runs/'+fwdir+'/output/fw_payload.elf').read_bytes();o=b.find(bytes.fromhex('d00dfeed'));tot=struct.unpack('>I',b[o+4:o+8])[0]
 with tempfile.TemporaryDirectory() as td:
  p=Path(td)/'x.dtb';p.write_bytes(b[o:o+tot])
  print(fwdir,'dtboff',hex(o),'size',tot)
  print('bootargs',subprocess.run(['fdtget','-t','s',str(p),'/chosen','bootargs'],capture_output=True,text=True).stdout.strip())
  print('timebase',subprocess.run(['fdtget','-t','x',str(p),'/cpus','timebase-frequency'],capture_output=True,text=True).stdout.strip())
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
