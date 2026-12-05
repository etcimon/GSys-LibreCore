python3 - <<'PY'
import re,subprocess,bisect,collections
log='/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/run-hyp8.log'
rows=[]
for l in open(log,errors='ignore'):
 m=re.search(r'cyc=(\d+) .*retired=(\d+) .*last_pc=([0-9a-f]+)',l)
 if m: rows.append((int(m.group(1)),int(m.group(2)),int(m.group(3),16)))
base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux'
out=subprocess.run(['/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm','-n',base],capture_output=True,text=True).stdout
sy=[]
for ln in out.splitlines():
 p=ln.split()
 if len(p)>=3:
  try:sy.append((int(p[0],16),p[2]))
  except:pass
sy.sort(); ad=[x[0] for x in sy]
def sym(pc):
 i=bisect.bisect_right(ad,pc)-1
 return sy[i][1] if i>=0 else '?'
for a,b in [(90,105),(105,119),(119,130),(130,150),(150,170),(170,190),(190,209)]:
 sam=[pc for cyc,ret,pc in rows if a*1000000<=cyc<b*1000000]
 c=collections.Counter(sym(pc) for pc in sam)
 print('slice',a,b,'n',len(sam),'top',', '.join(f'{k}:{v}' for k,v in c.most_common(12)))
PY
