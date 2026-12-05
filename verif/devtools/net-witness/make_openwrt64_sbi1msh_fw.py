import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
import hashlib,struct,subprocess,tempfile,os
src=Path('/opt/testharness/runs/fw1cpu-openwrt-norand64sbi/output/fw_payload.elf')
outdir=Path('/opt/testharness/runs/fw1cpu-openwrt-norand64sbi1msh/output')
outdir.mkdir(parents=True,exist_ok=True)
dst=outdir/'fw_payload.elf'
b=bytearray(src.read_bytes())
magic=b'\xd0\x0d\xfe\xed'
offs=[];pos=0
while True:
 pos=b.find(magic,pos)
 if pos<0:break
 offs.append(pos);pos+=4
print('dtb magic offsets',[hex(x) for x in offs])
assert offs
off=offs[0]
tot=struct.unpack('>I',b[off+4:off+8])[0]
print('using',hex(off),'totalsz',hex(tot))
dtb=bytes(b[off:off+tot])
with tempfile.TemporaryDirectory() as td:
 p=Path(td)/'fw.dtb';p.write_bytes(dtb)
 subprocess.run(['fdtput','-t','x',str(p),'/cpus','timebase-frequency','0x000f4240'],check=True)
 subprocess.run(['fdtput','-t','s',str(p),'/chosen','bootargs','console=hvc0 earlycon=sbi maxcpus=2 root=/dev/ram rw init=/bin/sh'],check=True)
 nb=p.read_bytes()
 print('dtb len',len(nb),'totalsz_new',hex(struct.unpack('>I',nb[4:8])[0]))
 assert len(nb)<=tot
 out=subprocess.run(['dtc','-I','dtb','-O','dts',str(p)],capture_output=True,check=True,text=True).stdout
 for line in out.splitlines():
  if 'timebase-frequency' in line or 'bootargs' in line:print('verify',line.strip())
 nb=nb+b'\x00'*(tot-len(nb))
 b[off:off+tot]=nb
dst.write_bytes(b)
sha=hashlib.sha256(b).hexdigest()
(outdir/'firmware.sha256').write_text(sha+'  fw_payload.elf\n')
print('wrote',dst,'sha256',sha)
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',capture=True,check=False,timeout=30);print(p.stdout);print(p.stderr[-800:]);r.close()
