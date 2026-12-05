SELECT r.id, r.tag, r.test, r.kind, r.verdict, r.last_cycle, r.ingested_utc
FROM run r
WHERE r.id >= 610
ORDER BY r.id DESC;
