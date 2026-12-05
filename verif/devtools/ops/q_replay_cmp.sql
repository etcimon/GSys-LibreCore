SELECT r.tag, c.cycle, c.hart, c.ret, c.flush_cyc, c.lu_replay, c.mem_viol, c.ldbuf_full
FROM census c JOIN run r ON r.id=c.run_id
WHERE r.tag IN ('hyp8-osbi-scalar-r129b-mmustaged-diag2', 'hyp8-osbi-scalar-r129-deep', 'hyp8-osbi-scalar-r127m')
  AND c.cycle IN (100000000, 200000000, 300000000, 316000000)
  AND c.mem_viol IS NOT NULL
ORDER BY c.cycle, r.tag;
