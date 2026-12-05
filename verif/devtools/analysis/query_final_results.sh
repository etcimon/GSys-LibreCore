python3 - <<'PY'
import json
p='/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/results.json'
r=json.load(open(p))
print('status',r.get('status'))
print('build keys')
for k in ['rc','modelSha256','runtimeDepFiles','runtimeDepChecked','harnessLog','buildLog']:
 print(k,r.get('build',{}).get(k))
print('pgo',r.get('compilerPgo'))
print('guard',r.get('guard'))
print('verilator',r.get('verilator'))
PY
ls -l /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/witness.json /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/run-hyp8.log 2>/dev/null
stat -c 'flowlog %s %y' /opt/testharness/runs/hyp8-storamic-scalar-bopt-flow/output/flow.log 2>/dev/null || true
