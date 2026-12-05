cd /mnt/e/cva6
TQ=verif/regress/remote/hyp8/tracedb/tq.sh
echo "######## casdiag2 stall events"
bash $TQ sql "SELECT e.cycle, e.etype, e.aux, substr(e.raw, instr(e.raw,'cyc='), 330) FROM event e JOIN run r ON r.id=e.run_id WHERE r.tag='mc-casdiag2-t1' AND e.class='stall' ORDER BY e.seq" 2>&1 | cut -c1-420
echo "######## casdiag2 run row + non-stall events"
bash $TQ sql "SELECT e.seq, e.cycle, e.class, e.etype, e.pc, e.addr, substr(e.aux,1,90) FROM event e JOIN run r ON r.id=e.run_id WHERE r.tag='mc-casdiag2-t1' AND e.class!='stall' ORDER BY e.seq" 2>&1 | cut -c1-260
echo "######## witness cycprog13: cycprog tail"
bash $TQ sql "SELECT e.cycle, substr(e.raw,1,330) FROM event e JOIN run r ON r.id=e.run_id WHERE r.tag='hyp8-witness-zicclsmfix-cycprog13' AND e.etype LIKE 'progress%' ORDER BY e.seq DESC LIMIT 6" 2>&1 | cut -c1-360
echo "######## witness cycprog13: other events"
bash $TQ sql "SELECT e.cycle, e.class, e.etype, substr(e.raw,1,200) FROM event e JOIN run r ON r.id=e.run_id WHERE r.tag LIKE 'hyp8-witness-zicclsmfix-%' AND e.etype NOT LIKE 'progress%' ORDER BY r.tag, e.seq LIMIT 20" 2>&1 | cut -c1-300
echo "######## witness census"
bash $TQ sql "SELECT r.tag, c.cycle, c.hart, c.kind, c.ret, c.ipc, c.flush_cyc, c.lu_replay, c.mem_viol, c.ldbuf_full FROM census c JOIN run r ON r.id=c.run_id WHERE r.tag='hyp8-witness-zicclsmfix-cycprog13' ORDER BY c.cycle, c.kind, c.hart" 2>&1 | cut -c1-200
