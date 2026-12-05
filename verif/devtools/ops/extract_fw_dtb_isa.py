import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
from pathlib import Path
import struct,subprocess,tempfile,os
for fw in ['/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf','/opt/testharness/runs/fw1cpu-openwrt-blshzfast/output/fw_payload.elf']:
 b=Path(fw).read_bytes();magic=b'\xd0\x0d\xfe\xed';pos=[];i=0
 while True:
  j=b.find(magic,i)
  if j<0:break
  pos.append(j);i=j+1
 print('FW',fw,'magic', [hex(x) for x in pos[:8]])
 for j in pos[:3]:
  if j+8>len(b):continue
  size=struct.unpack('>I',b[j+4:j+8])[0]
  if size<100 or size>200000 or j+size>len(b):continue
  out='/tmp/fwdtb%d.dtb'%j;open(out,'wb').write(b[j:j+size])
  p=subprocess.run(['dtc','-I','dtb','-O','dts',out],capture_output=True,text=True)
  txt=p.stdout
  isa=[]
  for ln in txt.splitlines():
   if 'riscv,isa' in ln or 'timebase-frequency' in ln:isa.append(ln.strip())
  print(' dtb',hex(j),'size',size,'dtc_rc',p.returncode,'isa',isa[:8])
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
