SELECT r.tag, r.test, COUNT(*) AS n_rvfi, MIN(v.cycle) AS c0, MAX(v.cycle) AS c1,
       SUM(CASE WHEN v.trap != 0 THEN 1 ELSE 0 END) AS n_trap
FROM rvfi v JOIN run r ON r.id=v.run_id
GROUP BY r.id
ORDER BY n_rvfi DESC
LIMIT 20;
