SELECT e.cycle, e.class, e.etype, e.addr, e.aux, substr(e.raw, 1, 140) AS raw_head
FROM event e
JOIN run r ON r.id=e.run_id
WHERE r.tag='hyp8-osbi-scalar-r127m'
  AND e.cycle BETWEEN 352554400 AND 352556000
ORDER BY e.cycle, e.seq
LIMIT 35;
