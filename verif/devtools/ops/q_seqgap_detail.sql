SELECT r.tag, e.pc, e.addr, COUNT(*) AS n, MIN(e.cycle) AS c0, MAX(e.cycle) AS c1,
       substr(MIN(e.raw), 1, 160) AS sample_raw
FROM event e
JOIN run r ON r.id=e.run_id
WHERE e.class='seqgap'
GROUP BY r.tag, e.pc, e.addr
ORDER BY n DESC
LIMIT 25;
