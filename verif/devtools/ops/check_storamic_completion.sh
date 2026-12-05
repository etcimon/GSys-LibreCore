R=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt
W=/opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500
echo RESULTS
ls -l "$R/output/results.json" 2>/dev/null || true
if test -f "$R/output/results.json"; then python3 - "$R/output/results.json" <<'PY'
import json,sys
x=json.load(open(sys.argv[1]))
for k in ['tag','model','modelSha256','model_sha256','state','result','verdict','build']:
 if k in x: print(k, x[k] if not isinstance(x[k],(dict,list)) else str(x[k])[:500])
print('keys', sorted(x)[:80])
PY
fi
echo MODEL
ls -l "$R/output/model/Variane_testharness" 2>/dev/null || true
sha256sum "$R/output/model/Variane_testharness" 2>/dev/null || true
echo PGO
echo gcda=$(find "$R/output/model/pgo" -name '*.gcda' 2>/dev/null | wc -l)
echo TRAIN_TAIL
tail -5 "$R/output/model/pgo-train/train1.log" 2>/dev/null || true
echo INTEG_PROC
ps -eo pid,etime,pcpu,cmd | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt|Vg6lc_testharness.mk' | grep -v grep | sed -n '1,5p' || true
echo WATCH
ps -eo pid,etime,cmd | grep -E 'watch_launch.py|storamicbopt2500' | grep -v grep | sed -n '1,8p' || true
ls -l "$W/output" 2>/dev/null | head -20 || true
echo WATCH_LOG
cat "$W/output/watch.log" 2>/dev/null | tail -30 || true
echo WITNESS_LOG
ls -l "$W/output/run-hyp8.log" "$W/output/uart.txt" "$W/output/witness.json" 2>/dev/null || true
grep -E '\[preload\] ckpt|STORAMIC_CKPT_STATE|\[boot\]|OpenSBI' "$W/output/run-hyp8.log" 2>/dev/null | head -25 || true
tail -10 "$W/output/uart.txt" 2>/dev/null || true
echo CANON_DB
python3 - <<'PY'
import sqlite3
try:
 db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
 for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtinitblj12-800','hyp8-bootwitness-camref-openwrtblshzmini64-500']:
  print(tag, db.execute('select verdict,last_cycle,log_mtime from run where tag=? and test=? order by id desc limit 1',(tag,'boot')).fetchone())
except Exception as e: print('dberr',e)
PY
