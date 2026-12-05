echo KSYM_BEGIN
ls -lh /opt/testharness/smt2pkg 2>/dev/null | grep -Ei 'system|map|vmlinux|image-openwrt|openwrt' | head -50
find /opt/testharness/smt2pkg -maxdepth 2 -type f \( -name 'System.map*' -o -name 'vmlinux*' \) -printf '%p %s\n' 2>/dev/null | head -30
echo KSYM_END
