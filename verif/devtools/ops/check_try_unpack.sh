grep -a -n -E 'Trying to unpack|Unpacking initramfs|Freeing initrd|Initramfs unpacking failed|rootfs image' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrd64-800/output/uart.txt 2>/dev/null | head -20
echo pos;grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrd64-800/output/run-hyp8.log 2>/dev/null|tail -1
