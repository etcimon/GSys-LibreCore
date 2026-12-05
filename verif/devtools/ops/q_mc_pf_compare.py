import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

sql = """
SELECT r.id,r.tag,r.test,r.verdict,r.last_cycle,
 MAX(CASE WHEN k.key='l2_hit' THEN CAST(k.value AS INT) END) l2h,
 MAX(CASE WHEN k.key='l2_miss' THEN CAST(k.value AS INT) END) l2m,
 MAX(CASE WHEN k.key='l3_hit' THEN CAST(k.value AS INT) END) l3h,
 MAX(CASE WHEN k.key='l3_miss' THEN CAST(k.value AS INT) END) l3m,
 MAX(CASE WHEN k.key='l3_pf_issue' THEN CAST(k.value AS INT) END) pfi,
 MAX(CASE WHEN k.key='l3_pf_useful' THEN CAST(k.value AS INT) END) pfu,
 MAX(CASE WHEN k.key='l3_pf_drop' THEN CAST(k.value AS INT) END) pfd,
 MAX(CASE WHEN k.key='l3_pf_cand' THEN CAST(k.value AS INT) END) pfcand,
 MAX(CASE WHEN k.key='l3_pf_wait' THEN CAST(k.value AS INT) END) pfwait,
 MAX(CASE WHEN k.key='l3_pf_noport' THEN CAST(k.value AS INT) END) pfnoport,
 MAX(CASE WHEN k.key='l3_pf_probebusy' THEN CAST(k.value AS INT) END) pfprobebusy,
 MAX(CASE WHEN k.key='aw_fire' THEN CAST(k.value AS INT) END) awf,
 MAX(CASE WHEN k.key='hub_aw_hold_other' THEN CAST(k.value AS INT) END) awhold,
 MAX(CASE WHEN k.key='ar_fire' THEN CAST(k.value AS INT) END) arf
FROM run r LEFT JOIN kv k ON k.run_id=r.id
WHERE r.test IN ('mc_l3_stride_scan','mc_l2_write_read','mc_branchy','mc_boot_sanity')
GROUP BY r.id
ORDER BY r.id DESC LIMIT 60;
"""
r=th.Remote(th.HOST); r.start_master()
cmd="python3 - <<'PY'\nimport sqlite3\ndb=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')\nprint('id tag test verdict cyc l2h l2m l3h l3m pfi pfu pfd cand wait noport probebusy awf awhold arf')\nfor row in db.execute(%r):\n print(' '.join('' if x is None else str(x) for x in row))\nPY" % sql
p=r.run(cmd,check=False,capture=True,timeout=60)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
