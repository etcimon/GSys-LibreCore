DB=/opt/testharness/tracedb/hyp8-trace.sqlite
ING=/opt/testharness/tracedb/ingest.py
ROOT=/opt/testharness/runs

echo "=== 1. Check & ingest recent/unprocessed runs ==="
to_ingest=""
for d in "$ROOT"/*/output; do
  tag=$(basename "$(dirname "$d")")
  have=0
  for f in run-hyp8.log smokes-results.json mc-directed-results.json; do
    [ -e "$d/$f" ] && have=1
  done
  [ "$have" = 1 ] || continue
  # ingest anything modified in last 7 days or matching cycq2/casack2/bootprobe/witness/coverage
  if echo "$tag" | grep -qE "cycq2|casack2|bootprobe|witness|coverage|smtt0|lrscfix|xbarprobe"; then
    to_ingest="$to_ingest $tag"
  elif find "$d" -maxdepth 1 -type f -mtime -7 2>/dev/null | grep -q .; then
    to_ingest="$to_ingest $tag"
  fi
done
echo "Ingesting tags:$(echo $to_ingest | wc -w)"
if [ -n "$to_ingest" ]; then
  python3 "$ING" --db "$DB" $to_ingest 2>&1 | grep -E "^\s+\+|^db:" | tail -40
fi

echo "=== 2. DB overview & schema ==="
python3 - "$DB" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
print("Tables:", [r[0] for r in c.execute("select name from sqlite_master where type in ('table','view')")])
print("Total runs:", c.execute("select count(*) from run").fetchone()[0])
print("\n-- Verdict counts --")
for r in c.execute("select verdict, count(*) from run group by verdict order by 2 desc"):
    print(f"  {str(r[0]):20s} {r[1]}")

print("\n-- Tests that have NEVER passed (excluding oracle_ok / boot / info) --")
never_pass = c.execute("""
    select test,
           group_concat(distinct verdict) as verdicts,
           count(*) as nruns,
           max(tag) as latest_tag,
           max(last_cycle) as max_cyc
    from run
    where test not in (select distinct test from run where verdict in ('pass','oracle_ok'))
    group by test
    order by nruns desc, test
""").fetchall()
for r in never_pass:
    print(f"  {str(r[0]):34s} n={r[2]:2d} verdicts={r[1]:30s} max_cyc={r[4]} latest={r[3]}")

print("\n-- Event classes & etypes (top 40) --")
for r in c.execute("select class, etype, count(*), count(distinct run_id) from event group by class, etype order by 3 desc limit 40"):
    print(f"  {str(r[0]):14s} {str(r[1]):26s} events={r[2]:8d} runs={r[3]:4d}")

print("\n-- Recent runs (cycq2 / casack2) --")
for r in c.execute("select id, tag, test, verdict, last_cycle, log_bytes from run where tag like '%cycq2%' or tag like '%casack2%' order by id"):
    print(f"  [{r[0]:3d}] {r[1]:28s} {r[2]:28s} {str(r[3]):14s} cyc={r[4]} bytes={r[5]}")
PY
