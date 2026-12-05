log=/opt/testharness/runs/hyp8-bootwitness-camref-openwrtblshzmini64-500/output/run-hyp8.log
echo ptwlow; grep -a '\[ptw-err\]' "$log" | awk '$2 ~ /t=/ {print}' | head -80
echo uart_late; grep -a -E 'Run /bin/sh|Freeing unused|clk: Disabling|Kernel panic|Attempted|shell|init' "$log" | tail -80
echo around111; grep -a -n 'ptw-err' "$log" | head -3
