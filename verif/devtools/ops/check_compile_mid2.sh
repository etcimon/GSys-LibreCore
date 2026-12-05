date -u +%FT%TZ
echo objs $(ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/*.o 2>/dev/null | wc -l) compile $(ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt4.*/(cc1plus|g\+\+|make)' | grep -v grep | wc -l)
python3 - <<'PY' 2>/dev/null || echo no-results
import json
x=json.load(open('/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/results.json'))
print(x.get('status'),x.get('build',{}).get('rc'),x.get('build',{}).get('modelSha256'))
PY
