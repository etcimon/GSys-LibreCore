ls -l /opt/testharness/smt2pkg/Image-openwrt-nohvc-zrone /opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf /opt/testharness/runs/fw1cpu-openwrt-initblj12r2/output/fw_payload.elf 2>/dev/null
python3 - <<'PY'
from pathlib import Path
for p in ['/opt/testharness/smt2pkg/Image-openwrt-nohvc-zrone','/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf']:
 b=Path(p).read_bytes();print(p,'len',len(b),'cpio070701 at0?',b[:6], 'first cpio idx',b.find(b'070701',0,100000000))
PY
