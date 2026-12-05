import sqlite3
c = sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
rows = c.execute('''
SELECT r.tag || '/' || COALESCE(r.test,'') AS tag,
  MAX(CASE WHEN k.key='l2_hit' THEN CAST(k.value AS INT) END) AS l2h,
  MAX(CASE WHEN k.key='l2_miss' THEN CAST(k.value AS INT) END) AS l2m,
  MAX(CASE WHEN k.key='l2_wupd' THEN CAST(k.value AS INT) END) AS l2wu,
  MAX(CASE WHEN k.key='l2_selfinv' THEN CAST(k.value AS INT) END) AS l2si,
  MAX(CASE WHEN k.key='l2_hold_r1' THEN CAST(k.value AS INT) END) AS l2r1,
  MAX(CASE WHEN k.key='l3_hit' THEN CAST(k.value AS INT) END) AS l3h,
  MAX(CASE WHEN k.key='l3_miss' THEN CAST(k.value AS INT) END) AS l3m,
  MAX(CASE WHEN k.key='l3_wupd' THEN CAST(k.value AS INT) END) AS l3wu,
  MAX(CASE WHEN k.key='l3_selfinv' THEN CAST(k.value AS INT) END) AS l3si,
  MAX(CASE WHEN k.key='hub_aw_hold_other' THEN CAST(k.value AS INT) END) AS awo,
  MAX(CASE WHEN k.key='hub_ar_hold' THEN CAST(k.value AS INT) END) AS arh
FROM kv k JOIN run r ON r.id = k.run_id
WHERE k.key IN ('l2_hit','l2_miss','l2_wupd','l2_selfinv','l2_hold_r1','l3_hit','l3_miss','l3_wupd','l3_selfinv','hub_aw_hold_other','hub_ar_hold')
GROUP BY r.id
HAVING l2h IS NOT NULL OR l3h IS NOT NULL
ORDER BY (COALESCE(l2h,0)+COALESCE(l2m,0)) DESC
LIMIT 25
''').fetchall()
print(f"{'tag':34s} {'l2h':>8s} {'l2m':>7s} {'l2%':>6s} {'l2wu':>7s} {'l2si':>5s} {'l3h':>7s} {'l3m':>7s} {'l3%':>6s} {'awo':>8s} {'arh':>5s}")
for tag,l2h,l2m,l2wu,l2si,l2r1,l3h,l3m,l3wu,l3si,awo,arh in rows:
    l2t = (l2h or 0)+(l2m or 0)
    l3t = (l3h or 0)+(l3m or 0)
    p2 = f"{100*(l2h or 0)/l2t:5.1f}%" if l2t else "   -  "
    p3 = f"{100*(l3h or 0)/l3t:5.1f}%" if l3t else "   -  "
    print(f"{tag[:34]:34s} {str(l2h or 0):>8s} {str(l2m or 0):>7s} {p2:>6s} {str(l2wu or 0):>7s} {str(l2si or 0):>5s} {str(l3h or 0):>7s} {str(l3m or 0):>7s} {p3:>6s} {str(awo or 0):>8s} {str(arh or 0):>5s}")
