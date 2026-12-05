SELECT r.tag, r.test, c.cycle, c.hart, c.ret, c.flush_cyc, c.lu_replay, c.mem_viol, c.ldbuf_full,
       ROUND(100.0 * c.mem_viol / MAX(1, c.ret), 2) AS viol_pct
FROM census c JOIN run r ON r.id=c.run_id
WHERE c.mem_viol > 20 AND c.ret > 500
GROUP BY r.id, c.hart
HAVING c.cycle = MAX(c.cycle)
ORDER BY viol_pct DESC
LIMIT 20;
