python3 - <<'PY'
import json,os,time
p='/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/results.json'
try:
 r=json.load(open(p));print('status',r.get('status'),'sourceFiles',r.get('sourceFiles'),'mismatch',r.get('mismatched'))
except Exception as e: print('no/invalid results',e)
print('mtime',os.path.getmtime(p) if os.path.exists(p) else None,'now',time.time())
PY
ps -o pid,etime,pcpu,stat,cmd -p 1316997 2>/dev/null || true
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/lint-hyp8*.log 2>/dev/null || true
tail -8 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/lint-hyp8.log 2>/dev/null || true
