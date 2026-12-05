import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
cmd="cd /opt/testharness/tracedb && python3 ingest.py --db hyp8-trace.sqlite > /tmp/ingest-backfill.out 2>&1; rc=$?; tail -30 /tmp/ingest-backfill.out; echo RC=$rc; python3 - <<'PY'\nimport sqlite3\ndb=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')\nprint('analysis rows',db.execute('select count(*) from event_analysis').fetchone()[0])\nprint('buckets',db.execute('select bucket,evidence,count(*) from event_analysis group by bucket,evidence order by count(*) desc limit 20').fetchall())\nprint('rc4',db.execute(\"select e.cycle,a.since_ack,a.bucket,a.evidence,a.series_max_ack from event e join event_analysis a on a.event_id=e.id where e.run_id=655 and e.etype='hang.fu1.op37' order by e.cycle desc limit 3\").fetchall())\nprint('wbuf',db.execute(\"select e.run_id,a.bucket,a.evidence,substr(e.raw,1,80) from event e join event_analysis a on a.event_id=e.id where e.class='wbuf' limit 5\").fetchall())\nPY"
rem=th.Remote(th.HOST)
try:
 rem.start_master(); p=rem.run(cmd,check=False,capture=True,timeout=180)
 print(p.stdout)
 if p.stderr: print(p.stderr,file=sys.stderr)
 sys.exit(p.returncode)
finally: rem.close()
