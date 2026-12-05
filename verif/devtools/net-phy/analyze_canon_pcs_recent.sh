python3 - <<'PY'
import re,subprocess,bisect,collections
log='/opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/run-hyp8.log'
rows=[]
for l in open(log,errors='ignore'):
 m=re.search(r'cyc=(\d+) .*retired=(\d+) .*last_pc=([0-9a-f]+)',l)
 if m: rows.append((int(m.group(1)),int(m.group(2)),int(m.group(3),16)))
if not rows: raise SystemExit('none')
last=rows[-1][0]; start=last-50000000
sam=[r for r in rows if r[0]>=start][-200:]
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
 return sy[i][1]+'+0x%x'%(pc-sy[i][0]) if i>=0 else hex(pc)
c=collections.Counter(sym(pc) for cyc,ret,pc in sam)
print('last',last,'window_start',start,'n',len(sam),'ret_delta',sam[-1][1]-sam[0][1] if len(sam)>1 else 0)
for k,v in c.most_common(35):print(v,k)
PY
