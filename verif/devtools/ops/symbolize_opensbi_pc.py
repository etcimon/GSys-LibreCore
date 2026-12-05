import sys,base64
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
pc=int(sys.argv[1],16) if len(sys.argv)>1 else 0x800087b8
remote='''
import subprocess,bisect
pc=PCREP
fw='/opt/testharness/runs/fw1cpu-openwrt-blshj12/output/fw_payload.elf'
nm='/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm'
rows=[]
for ln in subprocess.run([nm,'-n',fw],capture_output=True,text=True).stdout.splitlines():
 p=ln.split()
 if len(p)>=3:
  try:rows.append((int(p[0],16),p[2]))
  except:pass
rows.sort();ad=[x[0] for x in rows];i=bisect.bisect_right(ad,pc)-1
print(rows[i] if i>=0 else '?',hex(pc-(rows[i][0] if i>=0 else pc)))
'''.replace('PCREP',str(pc))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3',capture=True,check=False,timeout=15);print(p.stdout);r.close()
