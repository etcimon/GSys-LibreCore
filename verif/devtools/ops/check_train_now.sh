date -u +%FT%TZ
ps -o pid,etime,pcpu,stat,comm -p 1374659 2>/dev/null || echo training-done
echo gcda $(ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/pgo/*.gcda 2>/dev/null | wc -l)
tail -5 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/build-harness.log 2>/dev/null
echo initlast
tail -2 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/uart.txt 2>/dev/null
grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/run-hyp8.log 2>/dev/null | tail -1
