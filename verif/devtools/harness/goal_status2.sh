date -u +%FT%TZ
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt5-2500 hyp8-bootwitness-camref-openwrtinitblj12r2-800; do echo ===$t; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*last_pc=\([0-9a-f]*\).*/cyc=\1 ret=\2 pc=\3/p'; tail -8 /opt/testharness/runs/$t/output/uart.txt 2>/dev/null | sed '/^$/d' | tail -4; echo errors:; grep -a -E 'Kernel panic|Oops|BUG:|%Error|STORAMIC_CKPT_ERROR|\*\*\* FAILED' /opt/testharness/runs/$t/output/run-hyp8.log /opt/testharness/runs/$t/output/uart.txt 2>/dev/null | tail -2 || echo none; done
echo exactness
cat /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/exactness.log 2>/dev/null | tail -8 || true
cat /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/exactness-vs-bopt2.json 2>/dev/null || true
echo procs
ps -o pid,stat,psr,%cpu,etime,args -p 216539,1461096,1434616 2>/dev/null
