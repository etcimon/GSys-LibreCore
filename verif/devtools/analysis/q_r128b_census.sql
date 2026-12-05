SELECT r.tag, c.cycle, c.hart, c.ret, ROUND(c.ipc,3) AS ipc
FROM census c
JOIN run r ON r.id=c.run_id
WHERE r.tag='hyp8-osbi-scalar-r128b'
  AND c.cycle >= 380000000
ORDER BY c.cycle
LIMIT 20;
