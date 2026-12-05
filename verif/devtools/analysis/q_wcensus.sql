SELECT r.tag, c.cycle, c.hart, c.ret, ROUND(c.ipc,3) AS ipc, c.flush_cyc, c.lu_replay, c.mem_viol, c.ldbuf_full
FROM census c
JOIN run r ON r.id=c.run_id
WHERE r.tag IN ('hyp8-witness-fast-openwrt', 'hyp8-witness-physdbg', 'hyp8-witness-zicclsmfix', 'hyp8-witness-zicclsm-all3', 'hyp8-witness-zicclsm-all4')
  AND c.hart IN (0, NULL)
ORDER BY r.id, c.cycle
LIMIT 80;
