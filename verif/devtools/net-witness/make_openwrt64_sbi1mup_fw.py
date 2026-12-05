import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
import hashlib,struct,subprocess,tempfile
src=Path('/opt/testharness/runs/fw1cpu-openwrt-norand64sbi1m/output/fw_payload.elf')
outdir=Path('/opt/testharness/runs/fw1cpu-openwrt-norand64sbi1mup/output');outdir.mkdir(parents=True,exist_ok=True)
b=bytearray(src.read_bytes());off=b.find(b'\xd0\x0d\xfe\xed');tot=struct.unpack('>I',b[off+4:off+8])[0]
print('dtb',hex(off),hex(tot))
with tempfile.TemporaryDirectory() as td:
 p=Path(td)/'fw.dtb';p.write_bytes(bytes(b[off:off+tot]))
 subprocess.run(['fdtput','-t','s',str(p),'/cpus/cpu@1','status','fail'],check=True)
 nb=p.read_bytes();nt=struct.unpack('>I',nb[4:8])[0]
 print('new totalsz',hex(nt),'len',len(nb))
 assert nt<=tot,(nt,tot)
 out=subprocess.run(['dtc','-I','dtb','-O','dts',str(p)],capture_output=True,check=True,text=True).stdout
 for i,line in enumerate(out.splitlines()):
  if 'cpu@1' in line: print('\n'.join(out.splitlines()[i:i+6]))
 nb=nb+b'\x00'*(tot-len(nb));b[off:off+tot]=nb
dst=outdir/'fw_payload.elf';dst.write_bytes(b);sha=hashlib.sha256(b).hexdigest();(outdir/'firmware.sha256').write_text(sha+'  fw_payload.elf\n')
print('sha256',sha)
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',capture=True,check=False,timeout=30);print(p.stdout);print(p.stderr[-800:]);r.close()
