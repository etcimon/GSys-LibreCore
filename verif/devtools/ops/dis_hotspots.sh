IMG=/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio-skipfree
OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump
for spec in '0x27f680 0x27fe00' '0x287f40 0x288040' '0x3c380 0x3c480' '0x3ed80 0x3ee80' '0x657b80 0x657c80'; do set -- $spec; echo ==== $1..$2; $OBJ -D -b binary -m riscv:rv64 --adjust-vma=0xffffffff80000000 --start-address=$(printf '0x%x' $((0xffffffff80000000+$1))) --stop-address=$(printf '0x%x' $((0xffffffff80000000+$2))) "$IMG" 2>&1 | sed -n '1,100p'; done
