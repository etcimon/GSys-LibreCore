echo BOPT2
python3 - <<'PY'
import json,os
p='/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/results.json'
try:
 r=json.load(open(p));print('status',r.get('status'),'sourceFiles',r.get('sourceFiles'),'buildrc',r.get('build',{}).get('rc'))
except Exception as e: print('no/invalid',e)
PY
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/lint-hyp8*.log 2>/dev/null | head || true
echo STORAMIC_TEST_EVIDENCE
find /opt/testharness/runs -maxdepth 4 -type f \( -name '*.log' -o -name 'results.json' \) 2>/dev/null | head -2000 | xargs grep -l -E 'CHECKPOINT_MODEL_PASS|CHECKPOINT_ENDPOINT_PASS|STORAMIC_MODEL_PASS' 2>/dev/null | tail -20 || true
