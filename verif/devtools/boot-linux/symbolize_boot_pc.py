import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import subprocess,bisect,sys
pc=int(sys.argv[1],16) if len(sys.argv)>1 else int('ffffffff802bde9c',16)
base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux'
rows=[]
for line in subprocess.run(['nm','-n',base],capture_output=True,text=True).stdout.splitlines():
 p=line.split()
 if len(p)>=3 and p[1] in 'tT':
  rows.append((int(p[0],16),p[2]))
addrs=[x[0] for x in rows];i=bisect.bisect_right(addrs,pc)-1
print(hex(pc),'norand-vmlinux-nearest',hex(rows[i][0]),rows[i][1],'delta',hex(pc-rows[i][0]))
for a,n in rows[max(0,i-3):i+5]:print(hex(a),n)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 - ffffffff802bde9c 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
