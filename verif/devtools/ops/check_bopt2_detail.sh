ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/results.json /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/model/Variane_testharness 2>/dev/null || true
python3 - <<'PY'
import json,os
p='/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/results.json'
try:
 r=json.load(open(p));print('status',r.get('status'),'rc',r.get('build',{}).get('rc'),'sha',r.get('build',{}).get('modelSha256'))
except Exception as e: print('bad results',e)
PY
tail -20 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/build-harness.log 2>/dev/null || true
find /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/model -name '*.o' 2>/dev/null | wc -l
