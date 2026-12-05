date -u +%FT%TZ
echo automation
ps auxww | grep -E 'auto-ingest-active|bootwatch_active|autostop-canonical' | grep -v grep || echo none
echo witnesses
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt2-2500 hyp8-bootwitness-camref-openwrtinitblj12r-800; do echo -n "$t "; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/cyc=\1 ret=\2/p'; done
echo bopt5objs $(ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/model/*.o 2>/dev/null | wc -l)
