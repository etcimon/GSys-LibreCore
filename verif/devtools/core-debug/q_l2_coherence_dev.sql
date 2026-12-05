SELECT r.tag, r.test,
       MAX(CASE WHEN k.key='l2_wupd' THEN CAST(k.value AS INTEGER) END) AS l2_wupd,
       MAX(CASE WHEN k.key='l2_selfinv' THEN CAST(k.value AS INTEGER) END) AS l2_sinv,
       MAX(CASE WHEN k.key='l3_wupd' THEN CAST(k.value AS INTEGER) END) AS l3_wupd,
       MAX(CASE WHEN k.key='l3_selfinv' THEN CAST(k.value AS INTEGER) END) AS l3_sinv,
       MAX(CASE WHEN k.key='l2_posted' THEN CAST(k.value AS INTEGER) END) AS l2_post,
       MAX(CASE WHEN k.key='l2_wtrk_full' THEN CAST(k.value AS INTEGER) END) AS l2_wtfull,
       MAX(CASE WHEN k.key='l2_rdtrk' THEN CAST(k.value AS INTEGER) END) AS l2_rdtrk,
       MAX(CASE WHEN k.key='hub_ar_hold' THEN CAST(k.value AS INTEGER) END) AS ar_hold
FROM kv k JOIN run r ON r.id=k.run_id
WHERE k.section='mc_cache'
GROUP BY r.id
HAVING l2_sinv > 0 OR l3_sinv > 0 OR ar_hold > 0 OR l2_wtfull > 0
ORDER BY l2_sinv DESC, ar_hold DESC
LIMIT 25;
