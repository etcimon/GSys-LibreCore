SELECT r.tag, e.cycle, e.etype, e.addr, e.pc, e.aux, e.raw
FROM event e JOIN run r ON r.id=e.run_id
WHERE e.etype = 'ptw.fetch.noncanonical'
   OR e.etype = 'ptw.fetch.kernel'
   OR e.etype = 'seqgap'
ORDER BY e.etype, e.cycle
LIMIT 40;
