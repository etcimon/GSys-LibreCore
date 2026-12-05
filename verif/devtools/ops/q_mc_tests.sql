SELECT r.id, r.tag, r.test, r.verdict, r.last_cycle, r.ingested_utc,
       (SELECT COUNT(*) FROM event e WHERE e.run_id=r.id) AS n_ev
FROM run r
WHERE r.test IN ('mc_shared_line_quiet', 'mc_sleep_gate_wake', 'mc_smode_parallel', 'mc_branchy', 'mc_cas_lock_handoff')
ORDER BY r.test, r.id DESC;
