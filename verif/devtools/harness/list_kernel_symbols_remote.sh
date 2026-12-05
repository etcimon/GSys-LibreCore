ls -l /opt/testharness/smt2pkg/System.map* /opt/testharness/smt2pkg/vmlinux* /opt/testharness/smt2pkg/Image* 2>/dev/null | head -40 || true
find /opt/testharness -maxdepth 3 -name 'System.map*' -o -name 'vmlinux*' 2>/dev/null | head -30 || true
