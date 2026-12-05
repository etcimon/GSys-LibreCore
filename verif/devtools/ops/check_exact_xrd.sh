date -u +%FT%TZ
tail -5 /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/exactness.log 2>/dev/null
cat /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/exactness-vs-bopt2.json 2>/dev/null || true
echo positions
for t in hyp8-bootwitness-camref-openwrtinitxrd64-800 hyp8-bootwitness-camref-storamicbopt5-2500 hyp8-bootwitness-camref-canonical2500r; do echo -n "$t ";grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null|tail -1|sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/\1 \2/p';done
ps -o pid,stat,psr,%cpu,etime,args -p $(python3 -c 'import json;print(json.load(open("/opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt5-2500/output/witness.json"))["pid"])' 2>/dev/null) 2>/dev/null
