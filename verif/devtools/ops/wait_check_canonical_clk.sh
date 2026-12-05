sleep 100
echo after-wait; date -u '+utc %F %T'
grep -a '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/run-hyp8.log|tail -1
echo uart-tail; tail -c 1800 /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/uart.txt|tr '\r' '\n'|tail -15
echo milestones; grep -a -E 'clk: Disabling unused|Freeing unused kernel image|Run /init|job control|procd' /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/uart.txt | tail -10
