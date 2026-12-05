date -u +%FT%TZ
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt2-2500 hyp8-bootwitness-camref-openwrtinitblj12-800; do echo -n "$t "; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/cyc=\1 ret=\2/p'; done
ps -o pid,etime,pcpu,psr,stat,comm -p 216539,1342810,1033944 2>/dev/null || true
