SELECT r.id, r.tag, r.test, r.kind, r.verdict, r.last_cycle, r.ingested_utc,
       (SELECT COUNT(*) FROM event_analysis a WHERE a.run_id=r.id AND a.bucket='primary-candidate') AS n_prim
FROM run r
WHERE r.verdict IS NOT NULL
  AND r.verdict NOT IN ('pass','PASS','shell','ok','OK')
ORDER BY r.id DESC
LIMIT 40;
