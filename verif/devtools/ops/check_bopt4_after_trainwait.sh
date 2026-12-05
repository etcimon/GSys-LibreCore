sleep 90
date -u +%FT%TZ
echo pgo-proc
ps -o pid,etime,pcpu,rss,stat,comm -p 1374659 2>/dev/null || echo training-done
echo gcda $(ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/pgo/*.gcda 2>/dev/null | wc -l)
echo harness
tail -8 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/build-harness.log 2>/dev/null
echo compile-procs
ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt4.*/(cc1plus|g\+\+|make)' | grep -v grep | wc -l
echo witnesses
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-storamicbopt2-2500; do echo -n "$t "; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/cyc=\1 ret=\2/p'; done
