date -u +%FT%TZ
echo build
echo objs $(ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/*.o 2>/dev/null | wc -l)
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/Variane_testharness 2>/dev/null || echo no-model
python3 - <<'PY' 2>/dev/null || echo no-results
import json
p='/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/results.json'
x=json.load(open(p)); print(x.get('status'),x.get('build',{}).get('rc'),x.get('build',{}).get('modelSha256'))
PY
echo ab
cat /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/state.txt 2>/dev/null || true
ps -o pid,etime,stat,comm -p $(cat /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/run_ab.pid 2>/dev/null || echo 0) 2>/dev/null || true
echo witnesses
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-storamicbopt2-2500; do echo -n "$t "; grep '\[cycprog\]' /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null | tail -1 | sed -n 's/.*cyc=\([0-9]*\).*retired=\([0-9]*\).*last_pc=\([0-9a-f]*\).*/cyc=\1 ret=\2 pc=\3/p'; done
echo fullinit_tail
tail -5 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitblj12-800/output/uart.txt 2>/dev/null
