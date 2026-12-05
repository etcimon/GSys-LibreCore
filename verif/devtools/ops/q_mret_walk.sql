SELECT r.tag, e.cycle, e.etype, e.addr, substr(e.raw, 1, 160) AS raw_head
FROM event e
JOIN run r ON r.id=e.run_id
WHERE r.tag='hyp8-osbi-scalar-r127m'
  AND e.etype='ptw.fetch.phys-alias'
  AND e.addr='00000000800004f0'
ORDER BY e.cycle
LIMIT 15;
