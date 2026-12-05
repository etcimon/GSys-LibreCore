SELECT r.tag, r.test, t.core, t.hart, t.retired, ROUND(t.ipc,3) AS ipc, t.last_cycle, t.max_gap, t.wfi
FROM thread t JOIN run r ON r.id=t.run_id
WHERE r.id >= 610 AND t.retired > 0
ORDER BY r.id DESC, t.core, t.hart
LIMIT 40;
