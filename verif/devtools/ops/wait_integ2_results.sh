for i in 1 2 3 4 5 6; do
 if [ -f /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix2/output/results.json ]; then break; fi
 sleep 10
done
echo results; grep -E '"status"|"rc"|modelSha256' /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix2/output/results.json 2>/dev/null | head -8
echo watch; cat /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/watch.log 2>/dev/null
echo witness; cat /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/witness.json 2>/dev/null | head -35
echo imcr; ps -o pid,stat,etime,args -p 1904683 2>/dev/null | cut -c1-130
