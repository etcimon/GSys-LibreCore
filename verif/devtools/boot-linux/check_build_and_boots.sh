echo BUILD_LINTS
for f in lint-scalar.log lint-smt2.log lint-storamic-scalar.log; do
 echo ==$f
 tail -5 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/$f 2>/dev/null || true
done
echo BUILD_TAIL
tail -5 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/model/build.log 2>/dev/null || true
echo INGEST
python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-openwrtblshzmini64-500 2>&1 | tail -12
echo DB
python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtinitblj12-800','hyp8-bootwitness-camref-openwrtblshzmini64-500']:
 r=db.execute('select verdict,last_cycle,last_retired,last_pc from run where tag=? and test=?',(tag,'boot')).fetchone()
 print(tag,r)
print('recent milestones')
for row in db.execute("select r.tag,e.cycle,e.etype,substr(e.raw,1,160) from event e join run r on r.id=e.run_id where r.tag in ('hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtinitblj12-800','hyp8-bootwitness-camref-openwrtblshzmini64-500') and e.class='uart' order by e.id desc limit 12"):
 print(*row,sep='|')
PY
echo UART_TAILS
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-openwrtblshzmini64-500; do echo ==$t; tail -8 /opt/testharness/runs/$t/output/uart.txt 2>/dev/null; done
