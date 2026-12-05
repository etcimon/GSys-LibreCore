python3 - <<'PY'
print(hex(859084595))
PY
echo runtail
tail -100 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/run-hyp8.log 2>/dev/null
echo uarttail
tail -80 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/uart.txt 2>/dev/null
echo process
ps -o pid,etime,stat,pcpu,comm -p 1033944 2>/dev/null || echo process-exited
echo tohostcontext
grep -n -E 'tohost|HTIF|exit|panic|Oops|BUG|Power off|reboot' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/run-hyp8.log /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/uart.txt 2>/dev/null | tail -30
