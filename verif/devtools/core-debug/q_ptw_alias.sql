SELECT r.tag, e.etype, e.addr, COUNT(*) AS n, MIN(e.cycle) AS c0, MAX(e.cycle) AS c1
FROM event e JOIN run r ON r.id=e.run_id
WHERE e.etype IN ('ptw.fetch.phys-alias', 'ptw.data.phys-alias', 'ptw.fetch.noncanonical')
GROUP BY r.tag, e.etype, e.addr
ORDER BY n DESC
LIMIT 30;
