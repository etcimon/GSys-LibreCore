SELECT r.id, r.tag, r.test, e.cycle, e.core, e.hart, e.class, e.etype, e.pc, e.aux, substr(e.raw, 1, 180) AS raw_head
FROM event e
JOIN run r ON r.id=e.run_id
WHERE r.id IN (641, 635)
ORDER BY r.id, e.cycle
LIMIT 60;
