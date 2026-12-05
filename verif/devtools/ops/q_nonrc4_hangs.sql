SELECT r.tag, r.test, r.verdict, r.last_cycle,
       e.cycle, e.core, e.hart, e.etype, e.pc, a.since_ack, a.series_max_ack, a.evidence,
       substr(e.raw, 1, 220) AS raw_head
FROM event_analysis a
JOIN event e ON e.id=a.event_id
JOIN run r ON r.id=a.run_id
WHERE a.bucket='primary-candidate'
  AND e.pc != '000000008000a014'
  AND e.class='hang'
ORDER BY r.id DESC, e.cycle ASC
LIMIT 80;
