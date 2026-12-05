import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
import re,bisect,collections,subprocess
TAG='hyp8-bootwitness-camref-openwrtinitxsstc12-800'
base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93'
nm='/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm'
out=subprocess.run([nm,'-n',base+'/vmlinux'],capture_output=True,text=True).stdout
syms=[]
for ln in out.splitlines():
 p=ln.split()
 if len(p)>=3:
  try:syms.append((int(p[0],16),p[2]))
  except:pass
syms.sort();addrs=[x[0] for x in syms]
def sym(pc):
 i=bisect.bisect_right(addrs,pc)-1
 return syms[i][1] if i>=0 else '?'
p=open('/opt/testharness/runs/'+TAG+'/output/run-hyp8.log','rb').read().decode('utf-8','ignore')
rows=[]
for line in p.splitlines():
 m=re.search(r'cyc=(\d+) hart=0 retired=\d+ last_pc=([0-9a-f]+)',line)
 if m:rows.append((int(m.group(1)),int(m.group(2),16)))
print('last',rows[-1] if rows else None,'rows',len(rows))
for start in [100_000_000,110_000_000,115_000_000]:
 sel=[(c,pc) for c,pc in rows if c>=start];hc=collections.Counter(pc for c,pc in sel);hs=collections.Counter()
 for pc,n in hc.items():hs[sym(pc)]+=n
 print('WINDOW',start,'samples',len(sel),'top',hs.most_common(14))
 print('exact',[(hex(pc),sym(pc),n) for pc,n in hc.most_common(8)])
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>/dev/null',capture=True,check=False,timeout=25);print(p.stdout);r.close()
