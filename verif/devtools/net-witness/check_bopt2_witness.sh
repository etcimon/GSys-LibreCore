echo proc
ps -o pid,etime,pcpu,psr,stat,args -p 1342810 2>/dev/null || true
taskset -pc 1342810 2>/dev/null || true
echo witness
cat /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2-2500/output/witness.json 2>/dev/null | head -40 || true
echo logtail
tail -30 /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2-2500/output/run-hyp8.log 2>/dev/null || true
echo compare-tail
tail -5 /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/run-hyp8.log 2>/dev/null || true
