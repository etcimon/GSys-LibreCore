SELECT r.id, r.tag, r.test, r.verdict, r.last_cycle, r.argv, r.model_sha
FROM run r
WHERE r.id IN (635, 641, 634, 632, 631);
