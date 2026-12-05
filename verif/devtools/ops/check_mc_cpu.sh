pid=1858710
ps -o pid,stat,%cpu,psr,nlwp,etime,args -p $pid | cut -c1-180
taskset -pc $pid|tail -1
grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrdzfast0imc-800/output/run-hyp8.log|tail -1
