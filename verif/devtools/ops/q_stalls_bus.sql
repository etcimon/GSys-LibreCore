SELECT r.tag, r.test, e.cycle, e.core, e.hart, e.class, e.etype, e.addr, e.pc, a.bucket, a.evidence, substr(e.raw, 1, 200) AS raw_head
FROM event_analysis a
JOIN event e ON e.id=a.event_id
JOIN run r ON r.id=a.run_id
WHERE a.evidence IN ('live-stall', 'addressed-bus-error')
ORDER BY r.id DESC, e.cycle ASC
LIMIT 40;
