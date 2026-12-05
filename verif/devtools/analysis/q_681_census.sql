SELECT c.cycle, c.hart, c.ret, ROUND(c.ipc,3) AS ipc, c.flush_cyc, c.lu_replay, c.mem_viol
FROM census c WHERE c.run_id=681 AND c.cycle >= 12000000 ORDER BY c.cycle, c.hart;
