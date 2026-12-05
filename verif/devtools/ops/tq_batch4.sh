cd /mnt/e/cva6
TQ=verif/regress/remote/hyp8/tracedb/tq.sh
echo "######## recent witness runs: boot-hart progress"
bash $TQ sql "SELECT r.id, r.tag, r.int_tag, r.last_cycle, r.verdict, (SELECT count(*) FROM uart u WHERE u.run_id=r.id) AS uart, (SELECT t.retired FROM thread t WHERE t.run_id=r.id AND t.core=0 AND t.hart=0) AS c0h0, (SELECT t.retired FROM thread t WHERE t.run_id=r.id AND t.core=0 AND t.hart=1) AS c0h1, (SELECT t.retired FROM thread t WHERE t.run_id=r.id AND t.core=1 AND t.hart=0) AS c1h0, r.ingested_utc FROM run r WHERE r.kind='witness' ORDER BY r.id DESC LIMIT 30" 2>&1 | cut -c1-230
echo "######## first cycprog per witness for core0 hart0"
bash $TQ sql "SELECT r.tag, e.cycle, substr(e.raw, instr(e.raw,' hart='), 60) FROM event e JOIN run r ON r.id=e.run_id WHERE r.kind='witness' AND e.etype LIKE 'progress%' AND e.raw LIKE '%gen_core[0]%' AND e.raw LIKE '% hart=0 %' AND r.id IN (SELECT id FROM run WHERE kind='witness' ORDER BY id DESC LIMIT 12) ORDER BY r.id DESC, e.seq LIMIT 60" 2>&1 | cut -c1-200
