echo FV2_BEGIN
find /opt/testharness -maxdepth 5 -type f \( -name 'vmlinux' -o -name 'System.map' -o -name 'vmlinux.elf' \) -printf '%p %s\n' 2>/dev/null | head -80
echo FV2_END
