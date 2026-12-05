import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
for elf in ['/opt/testharness/runs/hyp8-net-netprobe-fw/output/fw_payload.elf','/opt/testharness/runs/hyp8-net-coherent-firmware2/output/build-linux-scalar/platform/generic/firmware/fw_payload.elf']:
 print('ELF',elf)
 import os,subprocess
 if not os.path.exists(elf): print('missing'); continue
 for tool in ['riscv64-linux-gnu-nm','riscv64-unknown-linux-gnu-nm','nm']:
  try:
   out=subprocess.check_output([tool,'-n',elf],stderr=subprocess.DEVNULL,timeout=10).decode(errors='replace').splitlines()
   print('tool',tool,'lines',len(out))
   vals=[]
   for line in out:
    parts=line.split()
    if len(parts)>=3:
     try: vals.append((int(parts[0],16),parts[2]))
     except: pass
   for target in [0xffffffff802cddb8,0xffffffff802ce068,0xffffffff80657870]:
    prev=None
    for a,n in vals:
     if a<=target: prev=(a,n)
     else: break
    print(hex(target),prev,'offset',hex(target-prev[0]) if prev else '?')
   break
  except Exception as e: pass
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=25);print(p.stdout);print(p.stderr);r.close()
