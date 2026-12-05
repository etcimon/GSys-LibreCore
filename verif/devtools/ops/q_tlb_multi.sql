SELECT e.id, e.etype, e.raw
FROM event e JOIN run r ON r.id=e.run_id
WHERE r.tag='hyp8-osbi-scalar-r129b-mmustaged-diag2'
  AND e.etype IN ('tlb.MULTI', 'tlb.?', 'tlb.UPD')
ORDER BY e.id DESC
LIMIT 30;
