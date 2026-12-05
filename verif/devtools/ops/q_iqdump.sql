SELECT r.tag, c.cycle, c.hart, MAX(c.ret) AS mret
FROM census c JOIN run r ON r.id=c.run_id
WHERE r.tag='hyp8-witness-iqdump' AND c.cycle >= 14000000
GROUP BY r.tag, c.cycle, c.hart
ORDER BY c.cycle, c.hart;
