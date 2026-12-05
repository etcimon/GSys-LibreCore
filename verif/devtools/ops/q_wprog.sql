SELECT r.tag, e.cycle, e.core, e.hart, e.pc, e.aux, e.detail
FROM event e
JOIN run r ON r.id=e.run_id
WHERE r.tag IN ('hyp8-witness-zicclsmfix', 'hyp8-witness-zicclsm-all3', 'hyp8-witness-zicclsm-all4')
  AND e.class='progress'
  AND e.core=0 AND e.hart=0
ORDER BY r.tag, e.cycle;
