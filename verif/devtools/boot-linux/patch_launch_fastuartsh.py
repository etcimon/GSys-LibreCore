import sys,base64,os,subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
from pathlib import Path
import hashlib
src=Path('/opt/testharness/runs/fw1cpu-openwrt-fastuartdbg/output/fw_payload.elf')
outdir=Path('/opt/testharness/runs/fw1cpu-openwrt-fastuartsh/output')
outdir.mkdir(parents=True,exist_ok=True)
b=bytearray(src.read_bytes())
old=b'console=ttyS0 earlycon=uart8250,mmio32,0x10000000 pty.legacy_count=0 initcall_debug'
new=b'console=ttyS0 earlycon=uart8250,mmio32,0x10000000 pty.legacy_count=0 rdinit=/bin/sh'
pos=b.find(old)
print('bootargs_pos',hex(pos),'oldlen',len(old),'newlen',len(new),new.decode())
if pos<0: raise SystemExit('fastuart bootargs not found')
b[pos:pos+91]=new+b'\x00'*(91-len(new))
dst=outdir/'fw_payload.elf';dst.write_bytes(b)
sha=hashlib.sha256(b).hexdigest();(outdir/'firmware.sha256').write_text(sha+'  fw_payload.elf\n')
print('sha256',sha)
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
sha=''
for line in p.stdout.splitlines():
    if line.startswith('sha256 '): sha=line.split()[1]
r.close()
if len(sha)!=64: raise SystemExit('package failed')
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag','hyp8-bootwitness-camref-openwrtfastuartsh400','--threads','1',
 '--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2', '--env',f'HYP8_FW_SHA256={sha}',
 '--env','HYP8_TOHOST=0x80041730','--env','HYP8_MAX_CYCLES=400000000',
 '--env','HYP8_PLUSARGS=+time_out=400000000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats',
 'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None)
print('launch sha',sha)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
