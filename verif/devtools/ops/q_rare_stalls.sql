SELECT r.tag, e.etype, COUNT(*) AS n, MIN(e.cycle) AS c0, MAX(e.cycle) AS c1,
       substr(MIN(e.raw), 1, 150) AS sample_raw
FROM event e JOIN run r ON r.id=e.run_id
WHERE e.class IN ('stall', 'coh', 'wbuf', 'axi')
  AND e.etype NOT IN ('axi.r.untagged', 'wbuf.drop')
GROUP BY r.tag, e.etype
ORDER BY n DESC
LIMIT 30;
