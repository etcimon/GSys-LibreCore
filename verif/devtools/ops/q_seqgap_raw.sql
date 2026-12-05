SELECT r.tag, e.cycle, e.pc, e.addr, e.raw
FROM event e JOIN run r ON r.id=e.run_id
WHERE e.class='seqgap'
ORDER BY r.id DESC, e.cycle ASC
LIMIT 15;
