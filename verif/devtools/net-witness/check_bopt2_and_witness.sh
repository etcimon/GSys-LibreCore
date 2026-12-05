echo BOPT2_RESULTS
python3 - <<'PY'
import json,os
p='/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/results.json'
try:
 r=json.load(open(p));print(r.get('status'),r.get('mismatched','')[:200] if isinstance(r.get('mismatched'),str) else r.get('mismatched'))
except Exception as e: print('no-results-yet',e)
PY
echo BOPT2_PROC
ps auxww | grep 'hyp8-integ-poshead-camref2-storamic-bopt2' | grep -v grep | sed -n '1,4p' || true
echo WITNESS
tail -6 /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/run-hyp8.log 2>/dev/null || true
tail -20 /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/uart.txt 2>/dev/null || true
