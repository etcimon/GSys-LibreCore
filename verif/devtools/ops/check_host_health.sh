date -u +%FT%TZ
free -g | head -2
ps -eo pid,stat,psr,%cpu,rss,etime,args --sort=-%cpu | grep -E 'Variane_testharness|watch_exactness' | grep -v grep | head -10
for t in hyp8-bootwitness-camref-openwrtinitxrd64-800 hyp8-bootwitness-camref-storamicbopt5-2500 hyp8-bootwitness-camref-canonical2500r; do echo $t $(grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/\1 \2/p'); done
