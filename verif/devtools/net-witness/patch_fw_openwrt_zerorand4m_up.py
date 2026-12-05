import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
from pathlib import Path
import hashlib,struct,subprocess,tempfile
src=Path('/opt/testharness/runs/fw1cpu-openwrt-zerorand64sbi1mup/output/fw_payload.elf')
outdir=Path('/opt/testharness/runs/fw1cpu-openwrt-zerorand64sbi4mup/output')
outdir.mkdir(parents=True,exist_ok=True)
b=bytearray(src.read_bytes())
off=b.find(b'\xd0\x0d\xfe\xed')
if off<0: raise SystemExit('dtb not found')
tot=struct.unpack('>I',b[off+4:off+8])[0]
print('dtb',hex(off),hex(tot))
with tempfile.TemporaryDirectory() as td:
    p=Path(td)/'fw.dtb';p.write_bytes(bytes(b[off:off+tot]))
    subprocess.run(['fdtput','-t','x',str(p),'/cpus','timebase-frequency','0x003d0900'],check=True)
    nb=p.read_bytes();nt=struct.unpack('>I',nb[4:8])[0]
    print('new totalsz',hex(nt),'len',len(nb))
    if len(nb)>tot: raise SystemExit('dtb grew beyond reserved space')
    out=subprocess.run(['dtc','-I','dtb','-O','dts',str(p)],capture_output=True,check=True,text=True).stdout
    for line in out.splitlines():
        if 'timebase-frequency' in line: print('verify',line.strip())
    nb=nb+b'\x00'*(tot-len(nb));b[off:off+tot]=nb
dst=outdir/'fw_payload.elf';dst.write_bytes(b)
sha=hashlib.sha256(b).hexdigest();(outdir/'firmware.sha256').write_text(sha+'  fw_payload.elf\n')
print('sha256',sha)
'''
enc=base64.b64encode(remote.encode()).decode()
p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
