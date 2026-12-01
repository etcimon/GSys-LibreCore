import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
import subprocess,bisect
nm='/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm'
fw='/opt/testharness/runs/fw1cpu-openwrt-blshzfast/output/fw_payload.elf'
out=subprocess.run([nm,'-n',fw],capture_output=True,text=True).stdout
sy=[]
for ln in out.splitlines():
 p=ln.split()
 if len(p)>=3:
  try:sy.append((int(p[0],16),p[1],p[2]))
  except:pass
sy.sort();ad=[x[0] for x in sy]
for x in [0x800087a0,0x80008944,0x800004c0,0x80005e48,0x80001000]:
 i=bisect.bisect_right(ad,x)-1
 print(hex(x),sy[i] if i>=0 else None,'off',hex(x-sy[i][0]) if i>=0 else '')
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>/dev/null',capture=True,check=False,timeout=15);print(p.stdout);r.close()
