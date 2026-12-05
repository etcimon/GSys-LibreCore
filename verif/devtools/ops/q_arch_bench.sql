SELECT r.tag, r.test, c.cycle, c.ret, ROUND(c.ipc,3) AS ipc,
       c.flush_cyc, c.lu_replay, c.mem_viol, c.ldbuf_full,
       substr(c.detail, instr(c.detail, 'retired '), 260) AS breakdown
FROM census c JOIN run r ON r.id=c.run_id
WHERE c.kind='final' AND c.hart=0 AND c.ret >= 1000
  AND r.id >= 550
ORDER BY r.test, c.ipc ASC
LIMIT 35;
