log=/opt/testharness/runs/hyp8-bootwitness-camref-openwrtblshzmini64-500/output/run-hyp8.log
echo errors; grep -a -n -E 'ptw-err|Active region|%Error' "$log" | tail -30
echo context; n=$(grep -a -n 'Active region' "$log"|tail -1|cut -d: -f1); [ -n "$n" ] && sed -n "$((n>60?n-60:1)),$((n+20))p" "$log"
