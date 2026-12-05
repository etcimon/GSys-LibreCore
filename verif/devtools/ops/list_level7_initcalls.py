import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
import subprocess,bisect,struct
base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93'
vml=base+'/vmlinux';tc='/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-'
out=subprocess.run([tc+'nm','-n',vml],capture_output=True,text=True).stdout
ordered=[]
for ln in out.splitlines():
 p=ln.split()
 if len(p)>=3:
  try:ordered.append((int(p[0],16),p[2]))
  except:pass
ordered.sort();addrs=[x[0] for x in ordered]
def sym(a):
 i=bisect.bisect_right(addrs,a)-1;return ordered[i][1] if i>=0 else '?'
# known addresses from prior extraction
s=0xffffffff807f2c80;e=0xffffffff807f2e68;secv=0xffffffff80a00000;seco=0x830000
# fallback hardcoded decimal values printed as hex in original: use symbols if available
sy=dict((n,a) for a,n in ordered)
s=sy.get('__initcall7_start',s);e=sy.get('__initcall_end',e)
b=open(vml,'rb').read();ents=[]
for a in range(s,e,8):
 off=seco+(a-secv);fp=struct.unpack_from('<Q',b,off)[0];ents.append(sym(fp))
for i,n in enumerate(ents):print(i,n)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=25);print(p.stdout);r.close()
