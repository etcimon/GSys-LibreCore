date -u +%FT%TZ
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-storamicbopt2-2500; do echo ===$t; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*last_pc=\([0-9a-f]*\).*/cyc=\1 ret=\2 pc=\3/p'; tail -5 /opt/testharness/runs/$t/output/uart.txt 2>/dev/null; done
echo faultscan
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-storamicbopt2-2500; do echo -n "$t "; grep -E 'Kernel panic|Oops|BUG:|%Error|STORAMIC_CKPT_ERROR' /opt/testharness/runs/$t/output/run-hyp8.log /opt/testharness/runs/$t/output/uart.txt 2>/dev/null | tail -2 || echo none; done
