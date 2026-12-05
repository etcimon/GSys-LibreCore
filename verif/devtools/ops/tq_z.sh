cd /mnt/e/cva6
TQ=verif/regress/remote/hyp8/tracedb/tq.sh
bash $TQ sql "SELECT tag, test, verdict, last_cycle, int_tag FROM run WHERE test LIKE '%amocas%' OR test LIKE '%cas_lock%' ORDER BY id DESC LIMIT 16" 2>&1 | cut -c1-170
