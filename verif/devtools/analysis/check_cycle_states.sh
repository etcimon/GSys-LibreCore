date -u +%FT%TZ
echo witnesses
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt2-2500 hyp8-bootwitness-camref-openwrtinitblj12r-800; do echo -n "$t "; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*last_pc=\([0-9a-f]*\).*/cyc=\1 ret=\2 pc=\3/p'; done
echo errors
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt2-2500 hyp8-bootwitness-camref-openwrtinitblj12r-800; do echo -n "$t "; grep -E 'Kernel panic|Oops|BUG:|%Error|STORAMIC_CKPT_ERROR|\*\*\* FAILED' /opt/testharness/runs/$t/output/run-hyp8.log /opt/testharness/runs/$t/output/uart.txt 2>/dev/null | tail -1 || echo none; done
echo bopt5train
ps -o pid,etime,%cpu,rss,args -p 1419394 2>/dev/null || echo done-or-missing
ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/model/pgo/*.gcda 2>/dev/null | wc -l
python3 - <<'PY' 2>/dev/null || echo no-results
import json
x=json.load(open('/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/results.json'))
print(x.get('status'),x.get('build',{}).get('rc'),x.get('build',{}).get('modelSha256'))
PY
echo uart-tails
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt2-2500 hyp8-bootwitness-camref-openwrtinitblj12r-800; do echo ===$t; tail -3 /opt/testharness/runs/$t/output/uart.txt 2>/dev/null; done
