SELECT r.tag, r.test, c.cycle, c.ret, ROUND(c.ipc,3) AS ipc,
       c.flush_cyc, c.lu_replay, c.mem_viol,
       substr(c.detail, instr(c.detail, 'retired '), 280) AS det
FROM census c JOIN run r ON r.id=c.run_id
WHERE c.hart=0 AND c.kind='final'
  AND r.id IN (
    SELECT MAX(r2.id) FROM run r2
    JOIN census c2 ON c2.run_id=r2.id AND c2.kind='final' AND c2.hart=0
    WHERE r2.test IN ('mc_branchy', 'mc_chase', 'mc_l2_write_read', 'mc_multi_writer_line',
                      'mc_smode_parallel', 'mc_store_load_new_line', 'mc_wrongpath_window',
                      'mini_l2_hot_scan', 'mc_l3_stride_scan', 'mc_zicclsm_ooo_overlap')
    GROUP BY r2.test
  )
GROUP BY r.id
ORDER BY ipc ASC;
