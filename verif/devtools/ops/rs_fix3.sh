L=/opt/testharness/runs/mc-lrscfix-cas-t1/output/zacas_amocas_d.log
awk '/^\[hang\] cyc=/{n++} n==1 && /^\[hang\]/' $L | grep -vE "SBX slot|IQ slot|^\[hang\] (iq|rob)\[" | sed -E 's/ at=TOP[^ ]*//' | cut -c1-420 | sed -n 2,40p
echo "--- finished tests so far ---"
python3 - <<'PY'
import json
d=json.load(open('/opt/testharness/runs/mc-lrscfix-cas-t1/output/mc-directed-results.json'))
for n,e in d['tests'].items(): print(n, e.get('state'), e.get('cycles'))
PY
