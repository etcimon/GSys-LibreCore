date -u +%FT%TZ
echo rates
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt2-2500 hyp8-bootwitness-camref-openwrtinitblj12-800; do echo -n "$t "; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/cyc=\1 ret=\2/p'; done
echo bopt4
ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt4' | grep -v grep | head -5 || true
tail -20 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/build-harness.log 2>/dev/null || echo no-build-log-yet
cat /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/results.json 2>/dev/null | python3 -c 'import sys,json; x=json.load(sys.stdin); print(x.get("status"),x.get("build",{}).get("rc"))' 2>/dev/null || true
echo uartlast
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitblj12-800; do echo $t; tail -3 /opt/testharness/runs/$t/output/uart.txt 2>/dev/null; done
