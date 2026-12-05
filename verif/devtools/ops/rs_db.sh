cd /opt/testharness/tracedb
ls -la | head -30
echo "== ingest.py usage =="
python3 ingest.py --help 2>&1 | head -40
echo "== docstring =="
sed -n 1,60p ingest.py
echo "== autoingest alive? =="
pgrep -af autoingest | head; tail -5 autoingest.log 2>/dev/null
echo "== schema =="
sqlite3 hyp8-trace.sqlite ".tables" 2>/dev/null || python3 - <<'PY'
import sqlite3
c=sqlite3.connect("/opt/testharness/tracedb/hyp8-trace.sqlite")
for n,s in c.execute("select name,sql from sqlite_master where type in ('table','view')"): print(s,"\n")
PY
