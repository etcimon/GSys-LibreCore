SELECT section, key, COUNT(*) AS n, COUNT(DISTINCT run_id) AS runs,
       MIN(value) AS min_v, MAX(value) AS max_v
FROM kv
GROUP BY section, key
ORDER BY section, key
LIMIT 80;
