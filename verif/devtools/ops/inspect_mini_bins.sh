rm -rf /tmp/minird-inspect; mkdir /tmp/minird-inspect; cd /tmp/minird-inspect && cpio -id --no-absolute-filenames < /opt/testharness/smt2pkg/minird-work/minird.cpio 2>/dev/null
cd /tmp/minird-inspect
ls -l bin/sh bin/ash bin/busybox lib/ld-musl-riscv64.so.1 lib/libc.so 2>&1
file bin/busybox bin/sh lib/ld-musl-riscv64.so.1 lib/libc.so 2>&1 || true
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-readelf
for x in bin/busybox lib/ld-musl-riscv64.so.1 lib/libc.so; do echo ===$x; $OBJ -hW "$x" 2>/dev/null | grep -E 'Class|Type|Machine|Entry'; $OBJ -lW "$x" 2>/dev/null | grep -E 'INTERP|LOAD|interpreter' | head -10; done
echo cpio-meta; cpio -itv < /opt/testharness/smt2pkg/minird-work/minird.cpio 2>/dev/null | grep -E 'bin/(sh|ash|busybox)$|ld-musl|libc.so' | head -20
