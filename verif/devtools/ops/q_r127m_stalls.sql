SELECT r.tag, c.cycle, c.ret, ROUND(c.ipc,3) AS ipc, c.detail
FROM census c JOIN run r ON r.id=c.run_id
WHERE r.tag='hyp8-osbi-scalar-r127m'
  AND c.hart=0
  AND c.cycle IN (100000000, 300000000, 600000000, 1000000000, 1500000000, 2670000000)
ORDER BY c.cycle;
