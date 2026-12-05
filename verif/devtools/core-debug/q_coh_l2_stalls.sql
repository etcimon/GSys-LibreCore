SELECT e.etype, e.aux, a.evidence, COUNT(*) AS n, COUNT(DISTINCT e.run_id) AS runs,
       MIN(r.tag) AS sample_tag, MAX(r.tag) AS latest_tag,
       substr(MIN(e.raw), 1, 140) AS sample_raw
FROM event e
JOIN run r ON r.id=e.run_id
LEFT JOIN event_analysis a ON a.event_id=e.id
WHERE e.class IN ('stall', 'axi', 'wbuf', 'assert', 'warn', 'unknown')
GROUP BY e.etype, e.aux, a.evidence
ORDER BY e.class, n DESC
LIMIT 60;
