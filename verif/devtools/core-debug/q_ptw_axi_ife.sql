SELECT e.class, e.etype, COUNT(*) AS n, COUNT(DISTINCT e.run_id) AS runs,
       COUNT(DISTINCT e.addr) AS dist_addr,
       MIN(e.addr) AS min_addr, MAX(e.addr) AS max_addr,
       substr(MIN(e.raw), 1, 120) AS sample_raw
FROM event e
WHERE e.class IN ('ptw', 'ife', 'seqgap')
GROUP BY e.class, e.etype
ORDER BY e.class, n DESC
LIMIT 60;
