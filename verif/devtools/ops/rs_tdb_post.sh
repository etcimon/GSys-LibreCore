DB=/opt/testharness/tracedb/hyp8-trace.sqlite
python3 - "$DB" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])

print("=== 1. Post-fix cycq2 runs (last_cycle & core0 thread) ===")
for r in c.execute("""
    select r.tag, r.test, r.verdict, r.last_cycle,
           (select retired from thread t where t.run_id=r.id and t.core=0 and t.hart=0 limit 1),
           (select retired from thread t where t.run_id=r.id and t.core=0 and t.hart=1 limit 1)
    from run r where r.tag like '%cycq2%' order by r.id
"""):
    print(f"  {r[0]:26s} {r[1]:28s} {str(r[2]):12s} cyc={r[3]:8d} c0h0={r[4]} c0h1={r[5]}")

print("\n=== 2. Remaining REAL hang.* events (excluding idle.*) ===")
for r in c.execute("""
    select e.etype, r.test, r.int_tag, count(*), min(e.cycle), min(e.pc), min(e.aux)
    from event e join run r on r.id=e.run_id
    where e.class='hang' and e.etype not like 'idle.%'
    group by e.etype, r.test, r.int_tag
    order by e.etype, min(e.cycle)
"""):
    print(f"  {r[0]:16s} {r[1]:28s} {str(r[2]):36s} n={r[3]:3d} cyc={r[4]:10d} pc={r[5]} aux={r[6]}")

print("\n=== 3. idle.* hang events (now properly separated!) ===")
for r in c.execute("select etype, count(*), count(distinct run_id) from event where etype like 'idle.%' group by etype"):
    print(f"  {r[0]:16s} events={r[1]:5d} runs={r[2]:3d}")

print("\n=== 4. Never-passed directed tests (excluding boot, oracle_ok, build_fail) ===")
for r in c.execute("""
    select test, group_concat(distinct verdict), count(*), max(last_cycle)
    from run
    where test != 'boot'
      and test not in (select distinct test from run where verdict in ('pass','oracle_ok'))
      and verdict != 'build_fail'
    group by test order by count(*) desc, test
"""):
    print(f"  {r[0]:30s} n={r[2]:2d} verdicts={r[1]:28s} max_cyc={r[3]}")

print("\n=== 5. Check mc-smtquantfix-t1/mc_smt_sibling_both_present why wedged ===")
for r in c.execute("""
    select e.cycle, e.core, e.etype, e.pc, e.aux
    from event e join run r on r.id=e.run_id
    where r.tag='mc-smtquantfix-t1' and r.test='mc_smt_sibling_both_present' and e.class='hang'
    limit 6
"""):
    print(" ", r)
PY
