date -u +%FT%TZ
echo position
grep '\[cycprog\]' /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2-2500/output/run-hyp8.log 2>/dev/null | tail -1
echo uart-tail
tail -10 /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2-2500/output/uart.txt 2>/dev/null
echo memorylines
grep -a -a -E 'Memory:|SLUB:' /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2-2500/output/uart.txt 2>/dev/null || true
echo bopt5phase
python3 - <<'PY' 2>/dev/null || echo no-results
import json
x=json.load(open('/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/results.json'))
print(x.get('status'),x.get('build',{}).get('rc'),x.get('build',{}).get('modelSha256'))
PY
ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/model/*.o 2>/dev/null | wc -l
ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt5/output/model' | grep -v grep | tail -3 || true
