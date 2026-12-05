date -u +%FT%TZ
echo positions
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt2-2500 hyp8-bootwitness-camref-openwrtinitblj12r2-800; do echo -n "$t "; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*/cyc=\1 ret=\2/p'; done
echo keytails
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt2-2500 hyp8-bootwitness-camref-openwrtinitblj12r2-800; do echo ===$t; tail -5 /opt/testharness/runs/$t/output/uart.txt 2>/dev/null | sed '/^$/d' | tail -3; done
echo bopt5
python3 - <<'PY' 2>/dev/null || echo no-results
import json
x=json.load(open('/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/results.json'))
print(x.get('status'),x.get('build',{}).get('rc'),x.get('build',{}).get('modelSha256'))
PY
ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/model/*.o 2>/dev/null | wc -l
pgrep -af 'hyp8-integ-poshead-camref2-storamic-bopt5/output/model|ld ' | tail -3 || true
echo abstate $(cat /opt/testharness/runs/hyp8-storamic-ab-bopt5/output/state.txt 2>/dev/null || echo none)
