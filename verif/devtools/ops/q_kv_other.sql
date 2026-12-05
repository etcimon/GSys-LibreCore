SELECT section, key, COUNT(*) AS n, MIN(value) AS min_v, MAX(value) AS max_v
FROM kv
WHERE section NOT IN ('equiv', 'mc_cache', 'mc_hub')
GROUP BY section, key
ORDER BY section, key
LIMIT 80;
