#!/bin/sh
# Isolated /dev/mem tohost-write mechanism test. Emits kmsg markers then
# writes the pass value (1) to physical 0x807ff000 through /dev/mem. In the
# non-memreserved build this validates whether a plain-RAM tohost write
# completes; in the memreserved build it reproduces the historical fatal
# write_mem store page fault quickly, without the entropy-livelocked probe
# sequence in between.
export PATH=/sbin:/bin:/usr/sbin:/usr/bin
echo "<2>TOHTEST_START" > /dev/kmsg 2>/dev/null
ls -l /dev/mem > /dev/kmsg 2>&1
printf '\x01\x00\x00\x00\x00\x00\x00\x00' | dd of=/dev/mem bs=1 seek=2155884544 count=8 2>/dev/null
echo "<2>TOHTEST_WRITE_RC=$?" > /dev/kmsg 2>/dev/null
echo "<2>TOHTEST_DONE" > /dev/kmsg 2>/dev/null
# if the write crashed the kernel we never get here; poweroff otherwise
poweroff -f 2>/dev/null
while true; do sleep 999; done
