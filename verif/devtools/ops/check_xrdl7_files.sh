ls -la /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrdl7-800/output 2>/dev/null | head -30
cat /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrdl7-800/output/witness.json 2>/dev/null | head -30
tail -30 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrdl7-800/output/runner.log 2>/dev/null || true
ps -o pid,stat,psr,%cpu,etime,args -p 1569250 2>/dev/null
ls -l /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrdl7-800/output/run-hyp8.log 2>/dev/null
