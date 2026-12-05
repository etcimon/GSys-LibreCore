SELECT r.tag, e.cycle, e.core, e.hart, e.class, e.etype, e.pc, a.bucket, a.evidence, a.since_ack, a.note
FROM event e
JOIN run r ON r.id=e.run_id
LEFT JOIN event_analysis a ON a.event_id=e.id
WHERE r.id IN (676, 677, 678)
  AND e.class IN ('hang','assert','stall','bus','wbuf')
ORDER BY r.id, e.cycle;
