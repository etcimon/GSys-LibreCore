import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

sql = """
SELECT r.id,r.tag,r.test,r.verdict,r.last_cycle,
 MAX(CASE WHEN k.key='l2_hit' THEN CAST(k.value AS INT) END) l2h,
 MAX(CASE WHEN k.key='l2_miss' THEN CAST(k.value AS INT) END) l2m,
 MAX(CASE WHEN k.key='l3_hit' THEN CAST(k.value AS INT) END) l3h,
 MAX(CASE WHEN k.key='l3_miss' THEN CAST(k.value AS INT) END) l3m,
 MAX(CASE WHEN k.key='l2_pf_issue' THEN CAST(k.value AS INT) END) l2pfi,
 MAX(CASE WHEN k.key='aw_fire' THEN CAST(k.value AS INT) END) awf,
 MAX(CASE WHEN k.key='wbusy' THEN CAST(k.value AS INT) END) wb
FROM run r LEFT JOIN kv k ON k.run_id=r.id
WHERE r.test IN ('mc_l3_stride_scan','mc_l2_write_read','mc_chase','mc_branchy','mc_boot_sanity')
GROUP BY r.id
ORDER BY r.id DESC LIMIT 40;
"""
r=th.Remote(th.HOST); r.start_master()
cmd="python3 - <<'PY'\nimport sqlite3\ndb=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')\nfor row in db.execute(%r):\n print(row)\nPY" % sql
p=r.run(cmd,check=False,capture=True,timeout=60)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
