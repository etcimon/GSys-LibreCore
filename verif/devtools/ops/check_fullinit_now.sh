date -u +%FT%TZ
tail -30 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/uart.txt 2>/dev/null || true
grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/run-hyp8.log 2>/dev/null | tail -2
ps -o pid,etime,pcpu,stat,comm -p 1033944 2>/dev/null || true
