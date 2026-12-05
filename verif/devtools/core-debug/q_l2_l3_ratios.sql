SELECT r.tag, r.test,
       MAX(CASE WHEN k.key='l2_hit' THEN CAST(k.value AS INTEGER) END) AS l2_hit,
       MAX(CASE WHEN k.key='l2_miss' THEN CAST(k.value AS INTEGER) END) AS l2_miss,
       MAX(CASE WHEN k.key='l2_bypass' THEN CAST(k.value AS INTEGER) END) AS l2_byp,
       MAX(CASE WHEN k.key='l2_wupd' THEN CAST(k.value AS INTEGER) END) AS l2_wupd,
       MAX(CASE WHEN k.key='l2_selfinv' THEN CAST(k.value AS INTEGER) END) AS l2_sinv,
       MAX(CASE WHEN k.key='l2_line_hold' THEN CAST(k.value AS INTEGER) END) AS l2_lhold,
       MAX(CASE WHEN k.key='l2_hold_r1' THEN CAST(k.value AS INTEGER) END) AS l2_hr1,
       MAX(CASE WHEN k.key='l2_hold_r2' THEN CAST(k.value AS INTEGER) END) AS l2_hr2,
       MAX(CASE WHEN k.key='l3_hit' THEN CAST(k.value AS INTEGER) END) AS l3_hit,
       MAX(CASE WHEN k.key='l3_miss' THEN CAST(k.value AS INTEGER) END) AS l3_miss
FROM kv k JOIN run r ON r.id=k.run_id
WHERE k.section='mc_cache'
GROUP BY r.id
HAVING l2_hit > 50 OR l2_miss > 50
ORDER BY l2_lhold DESC, l2_miss DESC
LIMIT 25;
