python3 - <<'PY'
import json,pathlib
p=pathlib.Path('/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/results.json')
x=json.load(open(p));b=x.get('build',{})
print('status',x.get('status'),'rc',b.get('rc'),'sha',b.get('modelSha256'))
print('tuning',json.dumps(b.get('nativeTuning'),sort_keys=True)[:1000])
for k in ['elapsedSeconds','verilateSeconds','compileSeconds','pgoTrainSeconds']:
 print(k,b.get(k))
PY
grep -a -E 'clock-skip|sink|packedMuxRows|stridedBitColumns|circularAgeCompares|wideMuxGuards|assertGuardHoists|MTask graph, final' /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/build-harness.log 2>/dev/null | tail -30
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/model/Variane_testharness 2>/dev/null
sha256sum /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/model/Variane_testharness 2>/dev/null
