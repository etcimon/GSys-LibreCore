date -u +%FT%TZ
for t in hyp8-bootwitness-camref-storamicbopt5-2500 hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitblj12r2-800; do echo ===$t; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/cyc=\1 ret=\2/p'; grep -a -E '\[preload\]|STORAMIC_CKPT_ERROR|%Error|Kernel panic|Oops|BUG:' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -4; done
ps -o pid,psr,%cpu,etime,args -p 1461096,1434616,216539 2>/dev/null
