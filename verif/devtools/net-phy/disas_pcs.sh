IMG=/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio-skipfree
OD=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
echo PC ffffffff80657ae4 OFF 657ae4
$OD -D -b binary -m riscv:rv64 --adjust-vma=0x657aa4 --start-address=0x657aa4 --stop-address=0x657b34 $IMG 2>/dev/null | sed -n "/^ *[0-9a-f]*:/p" | head -24
echo PC ffffffff8063cbc4 OFF 63cbc4
$OD -D -b binary -m riscv:rv64 --adjust-vma=0x63cb84 --start-address=0x63cb84 --stop-address=0x63cc14 $IMG 2>/dev/null | sed -n "/^ *[0-9a-f]*:/p" | head -24
echo PC ffffffff801d51ea OFF 1d51ea
$OD -D -b binary -m riscv:rv64 --adjust-vma=0x1d51aa --start-address=0x1d51aa --stop-address=0x1d523a $IMG 2>/dev/null | sed -n "/^ *[0-9a-f]*:/p" | head -24
echo PC ffffffff80154844 OFF 154844
$OD -D -b binary -m riscv:rv64 --adjust-vma=0x154804 --start-address=0x154804 --stop-address=0x154894 $IMG 2>/dev/null | sed -n "/^ *[0-9a-f]*:/p" | head -24
echo PC ffffffff8064b624 OFF 64b624
$OD -D -b binary -m riscv:rv64 --adjust-vma=0x64b5e4 --start-address=0x64b5e4 --stop-address=0x64b674 $IMG 2>/dev/null | sed -n "/^ *[0-9a-f]*:/p" | head -24
echo PC ffffffff801d25c2 OFF 1d25c2
$OD -D -b binary -m riscv:rv64 --adjust-vma=0x1d2582 --start-address=0x1d2582 --stop-address=0x1d2612 $IMG 2>/dev/null | sed -n "/^ *[0-9a-f]*:/p" | head -24
echo PC ffffffff801d1b14 OFF 1d1b14
$OD -D -b binary -m riscv:rv64 --adjust-vma=0x1d1ad4 --start-address=0x1d1ad4 --stop-address=0x1d1b64 $IMG 2>/dev/null | sed -n "/^ *[0-9a-f]*:/p" | head -24
echo PC ffffffff80152864 OFF 152864
$OD -D -b binary -m riscv:rv64 --adjust-vma=0x152824 --start-address=0x152824 --stop-address=0x1528b4 $IMG 2>/dev/null | sed -n "/^ *[0-9a-f]*:/p" | head -24
