SELECT r.tag, r.test,
       MAX(CASE WHEN k.key='aw_fire' THEN CAST(k.value AS INTEGER) END) AS aw_fire,
       MAX(CASE WHEN k.key='hub_aw_sc_collide' THEN CAST(k.value AS INTEGER) END) AS sc_coll,
       MAX(CASE WHEN k.key='hub_aw_hold_other' THEN CAST(k.value AS INTEGER) END) AS aw_hold,
       MAX(CASE WHEN k.key='wbusy' THEN CAST(k.value AS INTEGER) END) AS wbusy,
       MAX(CASE WHEN k.key='mem_nready' THEN CAST(k.value AS INTEGER) END) AS mem_nr,
       MAX(CASE WHEN k.key='ar_fire' THEN CAST(k.value AS INTEGER) END) AS ar_fire,
       MAX(CASE WHEN k.key='l2_hit' THEN CAST(k.value AS INTEGER) END) AS l2_hit,
       MAX(CASE WHEN k.key='l2_miss' THEN CAST(k.value AS INTEGER) END) AS l2_miss
FROM kv k JOIN run r ON r.id=k.run_id
WHERE k.section IN ('mc_cache', 'mc_hub')
GROUP BY r.id
HAVING aw_fire > 100
ORDER BY aw_hold DESC
LIMIT 25;
