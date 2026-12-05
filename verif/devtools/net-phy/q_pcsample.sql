SELECT r.tag, p.region, p.priv, COUNT(*) AS samples,
       COUNT(DISTINCT p.pc) AS dist_pc,
       MIN(p.cycle) AS c0, MAX(p.cycle) AS c1
FROM pc_sample p JOIN run r ON r.id=p.run_id
GROUP BY r.tag, p.region, p.priv
ORDER BY samples DESC
LIMIT 30;
