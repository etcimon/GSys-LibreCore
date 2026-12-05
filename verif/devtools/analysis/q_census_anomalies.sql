SELECT r.tag, r.test, r.kind,
       MAX(c.cycle) AS max_cyc,
       MAX(c.ret) AS max_ret,
       MAX(c.flush_cyc) AS max_flush,
       MAX(c.lu_replay) AS max_lu_replay,
       MAX(c.mem_viol) AS max_mem_viol,
       MAX(c.ldbuf_full) AS max_ldbuf_full
FROM census c
JOIN run r ON r.id=c.run_id
GROUP BY r.id
HAVING MAX(c.lu_replay) > 0 OR MAX(c.mem_viol) > 0 OR MAX(c.ldbuf_full) > 0
ORDER BY MAX(c.mem_viol) DESC, MAX(c.lu_replay) DESC
LIMIT 40;
