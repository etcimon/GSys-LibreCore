ls -lh /opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty-xrd64* 2>/dev/null
which objdump; objdump -i 2>/dev/null | grep -i riscv | head || true
