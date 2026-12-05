ls -la /opt/testharness/smt2pkg 2>/dev/null | sed -n '1,100p'
find /opt/testharness/smt2pkg -maxdepth 3 -type f \( -name 'jitterentropy*' -o -name 'sha3*' -o -name '*.config' -o -name 'config-*' \) 2>/dev/null | head -50
find /opt/testharness -maxdepth 4 -type d \( -name 'linux*' -o -name 'openwrt*' \) 2>/dev/null | head -50
