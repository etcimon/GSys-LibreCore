sleep 3
echo bopt5procs
ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt5' | grep -v grep | head -8 || true
for p in $(ps auxww | awk '/hyp8-integ-poshead-camref2-storamic-bopt5/ && !/awk/ {print $2}'); do taskset -pc 5,11 $p 2>/dev/null || true; done
echo witness positions
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-storamicbopt2-2500; do echo -n "$t "; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/cyc=\1 ret=\2/p'; done
echo initnew
tail -8 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/uart.txt 2>/dev/null
