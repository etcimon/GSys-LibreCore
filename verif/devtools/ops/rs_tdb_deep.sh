DB=/opt/testharness/tracedb/hyp8-trace.sqlite
python3 - "$DB" <<'PY'
import sqlite3, sys, os, glob
c = sqlite3.connect(sys.argv[1])

print("=== 0. Un-ingested run dirs with results/logs on disk ===")
ingested = set(r[0] for r in c.execute("select distinct tag from run"))
missing = []
for d in sorted(glob.glob("/opt/testharness/runs/*/output")):
    tag = os.path.basename(os.path.dirname(d))
    if tag in ingested: continue
    files = [f for f in ("run-hyp8.log","smokes-results.json","mc-directed-results.json") if os.path.isfile(os.path.join(d,f))]
    if files:
        missing.append((tag, files))
print(f"Total un-ingested tags on disk: {len(missing)}")
for tag, files in missing[-25:]:
    print(f"  {tag:42s} {files}")

print("\n=== 1. ALL assert.* and wbuf.* and non-standard error events ===")
for r in c.execute("""
    select e.run_id, r.tag, r.test, r.int_tag, e.cycle, e.core, e.hart, e.etype, e.pc, e.addr, e.raw
    from event e join run r on r.id=e.run_id
    where e.class in ('assert','wbuf') or e.etype like '%err%' or e.etype like '%fail%' or e.etype like '%noncanonical%'
    order by e.class, e.etype, e.id limit 40
"""):
    print(f"  [{r[0]}] {r[1]}/{r[2]} ({r[3]}) cyc={r[4]} c={r[5]} h={r[6]} {r[7]} pc={r[8]} addr={r[9]} :: {str(r[10])[:160]}")

print("\n=== 2. ALL hang.* etypes grouped by (etype, test, int_tag) ===")
for r in c.execute("""
    select e.etype, r.test, r.int_tag, r.tag, count(*), min(e.cycle), min(e.pc), min(e.raw)
    from event e join run r on r.id=e.run_id
    where e.class='hang'
    group by e.etype, r.test, r.int_tag, r.tag
    order by e.etype, min(e.cycle)
"""):
    print(f"  {r[0]:16s} {r[1]:28s} {str(r[2]):30s} n={r[4]:3d} cyc={r[5]:8d} pc={r[6]} :: {str(r[7])[:110]}")

print("\n=== 3. axi.r.untagged, seqgap, ptw.fetch.phys-alias by run ===")
for cls in ('axi','seqgap','ptw'):
    print(f"  -- class={cls} --")
    for r in c.execute("""
        select r.id, r.tag, r.test, r.int_tag, e.etype, count(*), min(e.cycle), max(e.cycle), min(e.raw)
        from event e join run r on r.id=e.run_id
        where e.class=?
        group by r.id, e.etype
        order by count(*) desc limit 15
    """, (cls,)):
        print(f"    [{r[0]:3d}] {r[1]:32s} {r[2]:18s} {str(r[3]):28s} {r[4]:24s} n={r[5]:6d} cyc={r[6]}..{r[7]} :: {str(r[8])[:90]}")

print("\n=== 4. Never-passed directed tests: events & census ===")
never = ('mc_shared_line_resident','mc_smode_parallel','mc_store_load_new_line','mc_branchy',
         'mc_chase','mc_csr_prologue','mc_l2_write_read','mc_two_inval_backpressure','mini_csr_pmp_probe')
for t in never:
    runs = c.execute("select id, tag, int_tag, verdict, last_cycle, log_bytes, log_path from run where test=? order by id", (t,)).fetchall()
    print(f"  ** {t}:")
    for r in runs:
        evs = c.execute("select etype, count(*) from event where run_id=? group by etype", (r[0],)).fetchall()
        cen = c.execute("select hart, ret, ipc, flush_cyc, lu_replay, mem_viol from census where run_id=? limit 4", (r[0],)).fetchall()
        print(f"     [{r[0]}] {r[1]} ({r[2]}) verdict={r[3]} cyc={r[4]} bytes={r[5]} evs={evs[:6]} cen={cen[:2]}")

print("\n=== 5. Census anomalies (mem_viol>0 or ldbuf_full>0 or lu_replay>100) ===")
for r in c.execute("""
    select r.id, r.tag, r.test, r.int_tag, cs.cycle, cs.hart, cs.ret, cs.ipc, cs.flush_cyc, cs.lu_replay, cs.mem_viol, cs.ldbuf_full
    from census cs join run r on r.id=cs.run_id
    where cs.mem_viol > 0 or cs.ldbuf_full > 0 or cs.lu_replay > 100
    order by cs.mem_viol desc, cs.lu_replay desc limit 20
"""):
    print(f"  [{r[0]:3d}] {r[1]:28s} {r[2]:24s} cyc={r[4]} h={r[5]} ret={r[6]} ipc={r[7]} flush={r[8]} lur={r[9]} viol={r[10]} ldbf={r[11]}")
PY

echo "=== 6. Final summary of mc-cycq2-l2hot-t1 and hyp8-bootprobe-cycq2-t1 ==="
f=/opt/testharness/runs/mc-cycq2-l2hot-t1/output/mini_l2_hot_scan.log
grep -E "SUCCESS|FAILED|mc_verdict|mc_cache\]|mc_hub\]|stall-census\] final.*hart=0" "$f" | head -8 | cut -c1-240
L=/opt/testharness/runs/hyp8-bootprobe-cycq2-t1/output/run-hyp8.log
grep -E "SUCCESS|FAILED|mc_verdict|mc_cache\]|smt-drain\] FINAL|stall-census\] final.*hart=[01]" "$L" | head -12 | cut -c1-240
