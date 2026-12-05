SELECT r.id, r.tag, r.test, r.kind, r.verdict, r.last_cycle,
       (SELECT COUNT(*) FROM event e WHERE e.run_id=r.id AND e.class='hang' AND e.etype NOT LIKE 'idle.%') AS n_hang,
       (SELECT COUNT(*) FROM event e WHERE e.run_id=r.id AND e.class='assert') AS n_assert,
       (SELECT COUNT(*) FROM event e WHERE e.run_id=r.id AND e.class='axi') AS n_axi
FROM run r
WHERE r.verdict LIKE 'fail%' OR r.verdict IN ('wedged', 'no-verdict')
ORDER BY r.id DESC
LIMIT 45;
