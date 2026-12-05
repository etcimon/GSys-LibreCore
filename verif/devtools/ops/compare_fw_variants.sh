for f in /opt/testharness/smt2pkg/out-openwrt-norand/fw_payload.elf /opt/testharness/smt2pkg/out/fw_payload.elf /opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf /opt/testharness/smt2pkg/out-openwrt-fastmem64/fw_payload.elf; do ls -l "$f" 2>/dev/null; sha256sum "$f" 2>/dev/null | cut -c1-64; done
python3 - <<'PY'
from pathlib import Path
files=[Path('/opt/testharness/smt2pkg/out-openwrt-norand/fw_payload.elf'),Path('/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf')]
if all(x.exists() for x in files):
 a=files[0].read_bytes();b=files[1].read_bytes();print('same',a==b,'lens',len(a),len(b))
 if len(a)==len(b):
  dif=[i for i,(x,y) in enumerate(zip(a,b)) if x!=y];print('ndif',len(dif),'first',dif[:10])
PY
