SELECT r.tag, e.cycle, e.core, e.etype, e.pc, e.aux, e.detail
FROM event e
JOIN run r ON r.id=e.run_id
WHERE r.tag IN ('hyp8-osbi-scalar-r128b', 'hyp8-osbi-scalar-r127m')
  AND e.class IN ('hang','assert','stall','bus')
ORDER BY r.tag, e.cycle
LIMIT 80;
