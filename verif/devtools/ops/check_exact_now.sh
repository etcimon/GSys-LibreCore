cat /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/exactness.log 2>/dev/null | tail -8
cat /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/exactness-vs-bopt2.json 2>/dev/null || true
grep -a -E 'Linux version|Memory:|Kernel panic|Oops|BUG:' /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/uart.txt 2>/dev/null | head -5
