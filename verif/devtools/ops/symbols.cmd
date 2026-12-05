python3 - <<'PY'
import subprocess, bisect, os
elf='/opt/testharness/runs/localmc-stage/output/fw_payload.elf'
nm='/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm'
if not os.path.exists(nm): nm='riscv-none-elf-nm'
try:
 out=subprocess.check_output([nm,'-n',elf],text=True,stderr=subprocess.DEVNULL,timeout=20)
except Exception as e:
 print('nm err',e); raise SystemExit
syms=[]
for ln in out.splitlines():
 parts=ln.split()
 if len(parts)>=3 and parts[1].lower() in 'tt':
  try: syms.append((int(parts[0],16),parts[2]))
  except: pass
syms.sort()
addrs=[0x800049da,0x800129ce,0x8000f726,0x8000f738,0x800085fe,0x8000ae5a,0x800002f2,0x80000882,0x8000a014,0x8000a518]
print('symbols',len(syms))
for a in addrs:
 i=bisect.bisect_right([x[0] for x in syms],a)-1
 if i>=0:
  print(hex(a),syms[i][1],'+',hex(a-syms[i][0]))
  for aa,n in syms[max(0,i-2):min(len(syms),i+4)]: print('  near',hex(aa),n)
 else: print(hex(a),'no symbol')
PY
