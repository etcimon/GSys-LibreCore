echo procs
ps -eo pid,stat,etime,pcpu,pmem,args | grep -E 'Variane_testharness|ingest|bootwatch|autostop' | grep -v grep | head -40
echo witness-cycles
for t in hyp8-bootwitness-camref-stqloopfixmini64-200 hyp8-bootwitness-camref-stqloopfix2mini64-200 hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800; do echo ===$t; grep cycprog /opt/testharness/runs/$t/output/run-hyp8.log 2>/dev/null|tail -1; done
echo exact
for t in hyp8-bootwitness-camref-stqloopfixmini64-200 hyp8-bootwitness-camref-stqloopfix2mini64-200; do echo ===$t; tail -3 /opt/testharness/runs/$t/output/exact-watch.log 2>/dev/null; done
echo db
python3 - <<'PY'
import sqlite3
c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for t in ['hyp8-bootwitness-camref-stqloopfixmini64-200','hyp8-bootwitness-camref-stqloopfix2mini64-200','hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800']:
 print(t,c.execute('select last_cycle,verdict from run where tag=?',(t,)).fetchone())
PY
