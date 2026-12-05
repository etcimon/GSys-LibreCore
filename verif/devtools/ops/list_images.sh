ls -l /opt/testharness/smt2pkg/Image* 2>/dev/null | head -50
find /opt/testharness/smt2pkg -maxdepth 2 -type f -name 'fw_payload*.elf' -o -name '*initrd*' 2>/dev/null | head -40
