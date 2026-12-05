cd /mnt/e/cva6
TQ=verif/regress/remote/hyp8/tracedb/tq.sh
echo "######## bounded1m: core0 hart0/hart1 + core1 hart0 cycprog over time"
bash $TQ sql "SELECT e.cycle, CASE WHEN e.raw LIKE '%gen_core[0]%' THEN 0 WHEN e.raw LIKE '%gen_core[1]%' THEN 1 WHEN e.raw LIKE '%gen_core[2]%' THEN 2 ELSE 3 END AS core, substr(e.raw, instr(e.raw,' hart='), 70) FROM event e JOIN run r ON r.id=e.run_id WHERE r.tag='hyp8-witness-zicclsmfix-bounded1m' AND e.etype LIKE 'progress%' AND (e.raw LIKE '%gen_core[0]%' OR (e.raw LIKE '%gen_core[1]%' AND e.raw LIKE '% hart=0 %')) ORDER BY e.seq" 2>&1 | cut -c1-140
echo "######## symbols near stuck pcs"
bash $TQ sql "SELECT image, printf('%x',addr), size, name FROM symbol WHERE (addr <= 2147559766 AND addr+max(size,4) > 2147559766) OR (addr <= 2147484394 AND addr+max(size,64) > 2147484394) ORDER BY addr" 2>&1 | cut -c1-200
bash $TQ sql "SELECT count(*), min(printf('%x',addr)), max(printf('%x',addr)) FROM symbol" 2>&1
bash $TQ sql "SELECT printf('%x',addr), size, name FROM symbol WHERE addr BETWEEN 2147559000 AND 2147560200 ORDER BY addr" 2>&1 | head -20
bash $TQ sql "SELECT printf('%x',addr), size, name FROM symbol WHERE addr BETWEEN 2147484200 AND 2147484500 ORDER BY addr" 2>&1 | head -20
