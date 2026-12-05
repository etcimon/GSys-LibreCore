import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
import subprocess,hashlib
A='/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf'
B='/opt/testharness/smt2pkg/out/fw_payload.elf'
OC='/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objcopy'
for sec in ['.text','.rodata','.payload','.tohost','.data']:
 vals=[]
 for f in [A,B]:
  out='/tmp/sec.bin'
  p=subprocess.run([OC,'-O','binary','--only-section='+sec,f,out],capture_output=True)
  if p.returncode: vals.append(('missing',''));continue
  b=open(out,'rb').read();vals.append((len(b),hashlib.sha256(b).hexdigest()))
 print(sec,vals,'same' if vals[0]==vals[1] else 'DIFF')
'''
r=th.Remote(th.HOST);r.start_master()
p=r.run('python3 - <<\'RP\'\n'+remote+'\nRP',check=False,capture=True,timeout=30)
print(p.stdout);print(p.stderr[-500:])
r.close()
