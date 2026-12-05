log=/opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/run-hyp8.log
echo key-events-tail
grep -a -E 'Unpacking initramfs|Freeing initrd|clk: Disabling|Run /|procd|shell|sh:|random: crng|crng init|jitter|entropy|login|Please press|init process' "$log" 2>/dev/null | tail -80
echo raw-tail
tail -30 "$log" 2>/dev/null
