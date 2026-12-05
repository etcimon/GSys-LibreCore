grep -a -n -E 'Active region|trigger index|ptw-err|Run /bin/sh' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtblshzmini64-500/output/run-hyp8.log 2>/dev/null | tail -80
echo ===tail; tail -100 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtblshzmini64-500/output/run-hyp8.log 2>/dev/null
