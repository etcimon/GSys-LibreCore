import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
pcs=[int(x,0) for x in sys.argv[1:]] or [0xffffffff802c0e58]
remote='''
import bisect,subprocess
pcs=PCSREP
v='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux'
nm='/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm'
rows=[]
for line in subprocess.run([nm,'-n',v],capture_output=True,text=True).stdout.splitlines():
 try:
  a=int(line[:16],16);rows.append((a,line.split(None,2)[-1]))
 except Exception: pass
addrs=[x[0] for x in rows]
for pc in pcs:
 i=bisect.bisect_right(addrs,pc)-1
 if i>=0: print(hex(pc),rows[i][1],'+',hex(pc-rows[i][0]))
'''.replace('PCSREP',repr(pcs))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
