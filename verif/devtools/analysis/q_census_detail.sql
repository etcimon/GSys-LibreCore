SELECT r.tag, r.test, c.cycle, c.hart, c.ret, ROUND(c.ipc,3) AS ipc,
       substr(c.detail, 1, 220) AS det
FROM census c
JOIN run r ON r.id=c.run_id
WHERE (r.tag='hyp8-osbi-scalar-r127m' AND c.cycle IN (100000000, 350000000, 370000000, 1000000000, 2670000000))
   OR (r.tag='hyp8-witness-zicclsmfix' AND c.cycle >= 12000000 AND c.hart=0)
   OR (r.tag='mc-coverage-t1' AND r.test='mc_multi_writer_line')
ORDER BY r.id, c.cycle, c.hart
LIMIT 30;
