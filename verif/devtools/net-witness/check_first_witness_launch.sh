sleep 55
echo ===watcher1
cat /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfixmini64-200/output/watch.log 2>/dev/null || true
cat /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfixmini64-200/output/witness.json 2>/dev/null || true
ps -eo pid,stat,etime,pcpu,args | grep 'stqloopfixmini64' | grep -v grep | head -8
echo ===run
tail -40 /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfixmini64-200/output/run-hyp8.log 2>/dev/null || true
echo ===build1hash
python3 - <<'PY'
import json,hashlib
p='/opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix/output/results.json'
try:
 d=json.load(open(p)); print(d.get('status'),d.get('build',{}).get('rc'),d.get('build',{}).get('modelSha256'))
except Exception as e: print(e)
PY
