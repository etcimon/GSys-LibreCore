import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
from pathlib import Path
import subprocess,re,hashlib
for fwdir in ['fw1cpu-openwrt-blshzrb','fw1cpu-openwrt-initzrb']:
 fw=Path('/opt/testharness/runs/'+fwdir+'/output/fw_payload.elf')
 print('===',fwdir)
 out=subprocess.run(['riscv-none-elf-readelf','-SW',str(fw)],capture_output=True,text=True).stdout
 for line in out.splitlines():
  if '.payload' in line or '.rodata' in line or '.text' in line: print(line[:180])
 b=fw.read_bytes();base=0xffffffff80000000
 # inspect both candidate payload bases for patch pattern at the kernel offsets
 for po in [0x1f000,0x21000,0x26000]:
  vals=[]
  for va in [0xffffffff8036138a,0xffffffff8036143e,0xffffffff803614a0]:
   f=po+(va-base);vals.append(b[f:f+8].hex() if f+8<=len(b) else 'out')
  print('cand',hex(po),vals)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|PATH=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin:$PATH python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
