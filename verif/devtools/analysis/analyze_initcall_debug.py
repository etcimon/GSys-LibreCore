import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r"""
import re,subprocess,bisect,collections
path='/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxsstc12-800/output/uart.txt'
text=open(path,errors='replace').read()
rows=[]
for m in re.finditer(r'initcall (ffffffff[0-9a-f]+) returned (-?\d+) after (\d+) usecs',text):
 rows.append((int(m.group(1),16),int(m.group(3))))
print('rows',len(rows),'total_us',sum(x[1] for x in rows))
base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux'
out=subprocess.run(['/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm','-n',base],capture_output=True,text=True).stdout
sy=[]
for ln in out.splitlines():
 p=ln.split()
 if len(p)>=3:
  try:sy.append((int(p[0],16),p[2]))
  except:pass
sy.sort();ad=[x[0] for x in sy]
def sym(a):
 i=bisect.bisect_right(ad,a)-1
 return (sy[i][1],a-sy[i][0]) if i>=0 else ('?',a)
agg=collections.Counter();cnt=collections.Counter()
for a,us in rows:s,off=sym(a);agg[s]+=us;cnt[s]+=1
print('top aggregate')
for s,us in agg.most_common(40):print(us,cnt[s],s)
print('top individual')
for a,us in sorted(rows,key=lambda x:x[1],reverse=True)[:35]:print(us,hex(a),sym(a))
"""
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=25);print(p.stdout);r.close()
