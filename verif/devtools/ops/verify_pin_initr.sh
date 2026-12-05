OUT=/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r-800/output
cat "$OUT/witness.json" 2>/dev/null | grep -E 'pid|tohost_addr|elfSha256' | head -10
PID=$(python3 - <<'PY' 2>/dev/null || true
import json
print(json.load(open('/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12r-800/output/witness.json'))['pid'])
PY
)
echo pid=$PID
if [ -n "$PID" ] && [ -d /proc/$PID ]; then taskset -pc 2,8 "$PID" 2>/dev/null || true; fi
head -20 "$OUT/run-hyp8.log" 2>/dev/null | grep -E 'tohost|rvf_tracer' || true
echo bopt5
ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/model/Variane_testharness 2>/dev/null && echo model-exists || echo no-model-yet
python3 - <<'PY' 2>/dev/null || echo no-results
import json
x=json.load(open('/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/results.json'))
print(x.get('status'),x.get('build',{}).get('rc'))
PY
ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt5|fw1cpu-stage' | grep -v grep | tail -4 || true
