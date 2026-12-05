DB=/opt/testharness/tracedb/hyp8-trace.sqlite
ING=/opt/testharness/tracedb/ingest.py
ROOT=/opt/testharness/runs
tags=""
for d in "$ROOT"/*/output; do
  tag=$(basename "$(dirname "$d")")
  if echo "$tag" | grep -qE "^(mc-|hyp8-bootprobe-|hyp8-witness-zicclsmfix|run_hyp8_mc_directed)"; then
    tags="$tags $tag"
  fi
done
echo "Force re-ingesting $(echo $tags | wc -w) tags..."
python3 "$ING" --db "$DB" --force $tags 2>&1 | grep -E "^\s+[+!]|^db:" | tail -30

python3 - "$DB" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
print("\n=== Post-fix Verdict Summary ===")
for r in c.execute("select verdict, count(*) from run group by verdict order by 2 desc"):
    print(f"  {str(r[0]):20s} {r[1]}")

print("\n=== Post-fix cycq2 runs (last_cycle & core0 thread) ===")
for r in c.execute("""
    select r.tag, r.test, r.verdict, r.last_cycle,
           (select retired from thread t where t.run_id=r.id and t.core=0 and t.hart=0 limit 1) as c0h0_ret,
           (select retired from thread t where t.run_id=r.id and t.core=0 and t.hart=1 limit 1) as c0h1_ret
    from run r where r.tag like %cycq2% order by r.id
"""):
    print(f"  {r[0]:26s} {r[1]:28s} {str(r[2]):12s} cyc={r[3]:8d} c0h0={r[4]} c0h1={r[5]}")

print("\n=== Remaining REAL hang.* events (excluding idle.wfi & idle.halted) ===")
for r in c.execute("""
    select e.etype, r.test, r.int_tag, count(*), min(e.cycle), min(e.pc)
    from event e join run r on r.id=e.run_id
    where e.class=hang and e.etype not like idle.%
    group by e.etype, r.test, r.int_tag
    order by e.etype, min(e.cycle)
"""):
    print(f"  {r[0]:16s} {r[1]:28s} {str(r[2]):36s} n={r[3]:3d} cyc={r[4]:10d} pc={r[5]}")

print("\n=== Never-passed directed tests (excluding boot & oracle_ok & build_fail) ===")
for r in c.execute("""
    select test, group_concat(distinct verdict), count(*), max(last_cycle)
    from run
    where test != boot
      and test not in (select distinct test from run where verdict in (pass,oracle_ok))
      and verdict != build_fail
    group by test order by count(*) desc, test
"""):
    print(f"  {r[0]:30s} n={r[2]:2d} verdicts={r[1]:28s} max_cyc={r[3]}")
PY
