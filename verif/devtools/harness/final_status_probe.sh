echo bopt2
ps -o pid,etime,pcpu,stat,args -p 1333370 2>/dev/null || echo make-done
cat /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/results.json 2>/dev/null | python3 -c 'import sys,json; x=json.load(sys.stdin); print(x.get("status"),x.get("build",{}).get("rc"),x.get("build",{}).get("modelSha256"))' 2>/dev/null || echo results-not-final
cat /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2-2500/output/watch.log 2>/dev/null | tail -5 || true
echo automation
ps auxww | grep -E '/tmp/(auto-ingest-active|bootwatch_active|autostop-canonical)' | grep -v grep || true
echo positions
python3 - <<'PY'
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtinitblj12-800','hyp8-bootwitness-camref-openwrtblshzmini64-500','hyp8-bootwitness-camref-storamicbopt2500']:
 print(tag,con.execute('select verdict,last_cycle,ingested_utc from run where tag=? and test="boot"',(tag,)).fetchone())
con.close()
PY
