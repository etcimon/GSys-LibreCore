import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import subprocess
base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux'
out=subprocess.run(['nm',base],capture_output=True,text=True).stdout
rows=[]
for line in out.splitlines():
    parts=line.split()
    if len(parts)>=3 and parts[2].startswith('__initcall_'):
        rows.append((int(parts[0],16),parts[2]))
print('count',len(rows))
for a,n in rows[:30]: print(hex(a),n)
print('last')
for a,n in rows[-20:]: print(hex(a),n)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=25);print(p.stdout);r.close()
