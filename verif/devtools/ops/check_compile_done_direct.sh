date -u +%FT%TZ
python3 - <<'PY' 2>/dev/null || echo no-results
import json
x=json.load(open('/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/results.json'))
print(x.get('status'),x.get('build',{}).get('rc'),x.get('build',{}).get('modelSha256'))
PY
echo objs $(ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/*.o 2>/dev/null | wc -l) compile $(ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt4.*/(cc1plus|g\+\+|make)' | grep -v grep | wc -l)
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/Variane_testharness 2>/dev/null
echo ab $(cat /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/state.txt 2>/dev/null)
ls /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/*.time 2>/dev/null | wc -l
