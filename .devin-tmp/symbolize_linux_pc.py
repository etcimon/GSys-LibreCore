import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
pc=int(sys.argv[1],16) if len(sys.argv)>1 else 0xffffffff804aac44
remote='''
import subprocess,bisect
pc=PCREP
base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93'
out=subprocess.run(['/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm','-n',base+'/vmlinux'],capture_output=True,text=True).stdout
sy=[]
for ln in out.splitlines():
 p=ln.split()
 if len(p)>=3:
  try:sy.append((int(p[0],16),p[2]))
  except:pass
sy.sort();ad=[x[0] for x in sy];i=bisect.bisect_right(ad,pc)-1
print(hex(pc),sy[i],hex(pc-sy[i][0]))
'''.replace('PCREP',str(pc))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>/dev/null',capture=True,check=False,timeout=15);print(p.stdout);r.close()
