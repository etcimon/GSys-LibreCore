date -u +%FT%TZ
echo bopt5
ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt5' | grep -v grep | head -5 || true
tail -10 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/build-harness.log 2>/dev/null || echo no-build-log
python3 - <<'PY' 2>/dev/null || echo no-results
import json
x=json.load(open('/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/results.json'))
print(x.get('status'),x.get('build',{}).get('rc'))
PY
echo witnesses
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt2-2500; do echo ===$t; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*last_pc=\([0-9a-f]*\).*/cyc=\1 ret=\2 pc=\3/p'; tail -4 /opt/testharness/runs/$t/output/uart.txt 2>/dev/null; done
echo errors
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-storamicbopt2-2500; do echo -n "$t "; grep -E 'Kernel panic|Oops|BUG:|%Error|STORAMIC_CKPT_ERROR' /opt/testharness/runs/$t/output/run-hyp8.log /opt/testharness/runs/$t/output/uart.txt 2>/dev/null | tail -1 || echo none; done
