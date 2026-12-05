import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
from pathlib import Path
import struct,subprocess
for fw in ['/opt/testharness/runs/fw1cpu-openwrt-blshzsstc12/output/fw_payload.elf','/opt/testharness/runs/fw1cpu-openwrt-initxsstc12/output/fw_payload.elf']:
 b=Path(fw).read_bytes();j=b.find(b'\xd0\x0d\xfe\xed');size=struct.unpack('>I',b[j+4:j+8])[0];out='/tmp/x.dtb';open(out,'wb').write(b[j:j+size]);txt=subprocess.run(['dtc','-I','dtb','-O','dts',out],capture_output=True,text=True).stdout
 print(fw,'timebase',[x.strip() for x in txt.splitlines() if 'timebase-frequency' in x][:1],'sstc','sstc' in txt,'zicclsm','zicclsm' in txt)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>/dev/null',capture=True,check=False,timeout=15);print(p.stdout);r.close()
