SELECT r.tag, r.test, c.kind, c.cycle, c.ret, ROUND(c.ipc,3) AS ipc,
       substr(c.detail, instr(c.detail, 'held '), 90) AS held_str
FROM census c JOIN run r ON r.id=c.run_id
WHERE c.hart=0 AND c.ret > 1000
  AND r.test != 'boot'
ORDER BY r.id DESC
LIMIT 25;
