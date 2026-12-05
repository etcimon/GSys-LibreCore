B=/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93
printf '' >/tmp/empty-initrd.list
$B/usr/gen_init_cpio /tmp/empty-initrd.list >/tmp/empty-initrd.cpio 2>/tmp/empty-initrd.err || echo rc:$?
ls -l /tmp/empty-initrd.cpio;cat /tmp/empty-initrd.err;python3 - <<'PY'
from pathlib import Path
b=Path('/tmp/empty-initrd.cpio').read_bytes()
print('len',len(b),'hex',b[:160].hex(),'trailer',b.find(b'TRAILER!!!'))
PY
