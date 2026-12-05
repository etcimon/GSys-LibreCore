date -u +%FT%TZ
echo bopt5
ps -o pid,etime,%cpu,rss,args -p 1419394 2>/dev/null || echo training-process-done
ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/model/pgo/*.gcda 2>/dev/null | wc -l
python3 - <<'PY' 2>/dev/null || echo no-results
import json
x=json.load(open('/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/results.json'))
print(x.get('status'),x.get('build',{}).get('rc'),x.get('build',{}).get('modelSha256'))
PY
echo buildtail
tail -12 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/build-harness.log 2>/dev/null || true
echo positions
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt2-2500 hyp8-bootwitness-camref-openwrtinitblj12r2-800; do echo -n "$t "; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/cyc=\1 ret=\2/p'; done
