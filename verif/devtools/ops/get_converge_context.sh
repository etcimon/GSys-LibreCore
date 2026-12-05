log=/opt/testharness/runs/hyp8-bootwitness-camref-openwrtblshzmini64-500/output/run-hyp8.log
if [ -f "$log" ]; then
 grep -a -n -B30 -A80 'Active region did not converge' "$log" | head -180
fi
