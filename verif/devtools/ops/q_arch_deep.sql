SELECT r.tag, r.test, c.cycle, c.ret, ROUND(c.ipc,3) AS ipc, c.detail
FROM census c JOIN run r ON r.id=c.run_id
WHERE c.hart=0 AND c.kind='final.core0'
  AND r.id IN (
    SELECT MAX(r2.id) FROM run r2
    JOIN census c2 ON c2.run_id=r2.id AND c2.kind='final.core0' AND c2.hart=0
    WHERE r2.test IN ('mc_branchy', 'mc_chase', 'mc_store_load_new_line', 'mc_csr_prologue',
                      'mc_fp_alu2_stress', 'mc_shared_line_quiet', 'mc_smode_parallel')
    GROUP BY r2.test
  )
ORDER BY ipc ASC;
