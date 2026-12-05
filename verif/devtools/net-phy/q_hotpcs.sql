SELECT p.pc, p.priv, p.region, COUNT(*) AS n, MIN(p.cycle) AS c0, MAX(p.cycle) AS c1
FROM pc_sample p JOIN run r ON r.id=p.run_id
WHERE r.tag='hyp8-osbi-scalar-r127m'
GROUP BY p.pc, p.priv, p.region
ORDER BY n DESC
LIMIT 25;
