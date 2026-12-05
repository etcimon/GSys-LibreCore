echo FV_BEGIN
find /opt/testharness -xdev -type f \( -name 'vmlinux' -o -name 'System.map' \) -printf '%p %s\n' 2>/dev/null | head -80
echo FV_END
