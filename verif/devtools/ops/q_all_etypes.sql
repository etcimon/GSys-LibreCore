SELECT e.class, e.etype, a.bucket, a.evidence,
       COUNT(*) AS n,
       COUNT(DISTINCT e.run_id) AS runs,
       COUNT(DISTINCT e.pc) AS dist_pc,
       COUNT(DISTINCT e.addr) AS dist_addr,
       MIN(e.cycle) AS min_cyc,
       MAX(e.cycle) AS max_cyc
FROM event e
LEFT JOIN event_analysis a ON a.event_id=e.id
GROUP BY e.class, e.etype, a.bucket, a.evidence
ORDER BY e.class, n DESC;
