import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import subprocess
base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux'
out=subprocess.run(['nm',base],capture_output=True,text=True).stdout
for line in out.splitlines():
 if '__initcall_' in line and any(x in line.lower() for x in ['tty','vt_','console','pty','fbmem']): print(line)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
