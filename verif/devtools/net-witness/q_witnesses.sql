SELECT r.id, r.tag, r.test, r.verdict, r.last_cycle, r.log_bytes, r.ingested_utc,
       (SELECT COUNT(*) FROM uart u WHERE u.run_id=r.id) AS n_uart,
       (SELECT MAX(e.cycle) FROM event e WHERE e.run_id=r.id AND e.class='progress') AS max_prog_cyc,
       (SELECT COUNT(*) FROM event e WHERE e.run_id=r.id AND e.class='hang') AS n_hang
FROM run r
WHERE r.tag LIKE '%zicclsm%' OR r.tag LIKE '%witness%'
ORDER BY r.id DESC
LIMIT 30;
