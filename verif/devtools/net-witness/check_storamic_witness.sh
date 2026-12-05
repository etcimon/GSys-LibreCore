wd=/opt/testharness/runs/hyp8-bootwitness-camref-storamic2500/output
ls -l $wd 2>/dev/null | head -20
echo watchlog; cat $wd/watch.log 2>/dev/null | tail -20
echo witness; cat $wd/witness.json 2>/dev/null | head -80
echo runtail; tail -30 $wd/run-hyp8.log 2>/dev/null
echo procs; ps auxww | grep -E 'storamic2500|camref2-storamic|watch_launch' | grep -v grep | tail -15
