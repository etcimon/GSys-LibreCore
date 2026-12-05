ps -eo pid,stat,psr,%cpu,etime,args | grep openwrtinitxrdl7 | grep -v grep | head -3
grep -a -E 'tohost_addr|preload|Kernel panic|%Error' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrdl7-800/output/run-hyp8.log 2>/dev/null | head -10
grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrdl7-800/output/run-hyp8.log 2>/dev/null | tail -1
