python3 - <<'PY'
from pathlib import Path
import subprocess,re,json,os
print('=== toolchains ===')
for p in sorted(Path('/opt/testharness/toolchains').glob('verilator-v5.008-g6lc*')):
 print(p, 'bin', (p/'bin/verilator_bin').exists())
 if (p/'bin/verilator_bin').exists():
  b=(p/'bin/verilator_bin').read_bytes()
  for s in [b'-fclock-skip-sink',b'-fclock-skip',b'fdfg-peephole-pack-bitwise-mux']:
   print(' ',s.decode(),s in b)
print('=== t4 build/driver key lines ===')
for f in [Path('/opt/testharness/runs/hyp8-zicclsm-all-t4/output/build_driver.log'),Path('/opt/testharness/runs/hyp8-zicclsm-all-t4/output/model/build.log')]:
 print('FILE',f,f.exists())
 if f.exists():
  txt=f.read_text(errors='replace')
  for ln in txt.splitlines():
   if any(k in ln for k in ['clock-skip','nativeTuning','tuning','verilator:','VLT_HOME','pgo','PGO','policy_vlt_args','--no-assert','fdfg','fast','gcc']): print(ln[:500])
print('=== t4 stats clockskip ===')
st=Path('/opt/testharness/runs/hyp8-zicclsm-all-t4/output/model/Vg6lc_testharness__stats.txt')
if st.exists():
 txt=st.read_text(errors='replace')
 for ln in txt.splitlines():
  if any(k.lower() in ln.lower() for k in ['clock skip','clock_skip','sink','mtask','threads','splitvar','unroll']): print(ln[:300])
print('=== model binary symbols strings ===')
exe=Path('/opt/testharness/runs/hyp8-zicclsm-all-t4/output/model/Variane_testharness')
if exe.exists():
 data=exe.read_bytes()
 for s in [b'clock skip',b'ClockSkip',b'__Vclock',b'vlClock']:
  print(s,data.find(s))
PY
