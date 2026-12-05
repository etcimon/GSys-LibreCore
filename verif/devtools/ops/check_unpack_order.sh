for t in hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-openwrtinitxrd64-800; do
 echo ===$t
 grep -a -n -E 'Unpacking initramfs|workingset|squashfs|io scheduler|Freeing initrd|clk: Disabling' /opt/testharness/runs/$t/output/uart.txt 2>/dev/null | head -20
 done
