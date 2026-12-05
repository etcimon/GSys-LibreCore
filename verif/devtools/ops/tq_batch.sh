cd /mnt/e/cva6
TQ=verif/regress/remote/hyp8/tracedb/tq.sh
echo "######## classes (cas + witness + stopped)"
bash $TQ classes -r mc-casdiag2-t1 -r mc-casfast-t1 -r mc-casstats-t1 -r hyp8-witness-zicclsmfix-bounded1m -r hyp8-witness-zicclsmfix-cycprog13 -r mc-coverage-t2 -r mc-coverage-t1 2>&1 | cut -c1-230
echo "######## hangs"
bash $TQ hangs -r mc-casdiag2-t1 -r mc-casfast-t1 -r hyp8-witness-zicclsmfix-bounded1m -r hyp8-witness-zicclsmfix-cycprog13 -r mc-coverage-t2 2>&1 | cut -c1-260 | head -60
echo "######## threads witness"
bash $TQ threads -r hyp8-witness-zicclsmfix-bounded1m -r hyp8-witness-zicclsmfix-cycprog13 2>&1 | cut -c1-200 | head -40
echo "######## verdict tally by tag (sql)"
bash $TQ sql "SELECT tag, verdict, count(*) FROM run WHERE tag IN ('mc-coverage-t1','mc-coverage-t2','mc-l2hot-bigbudget','mc-casdiag2-t1','mc-casfast-t1','mc-casstats-t1','mc-casstall-t1','mc-casdiag-t1','mc-shootfix-mc','mc-shootfix-t1') GROUP BY tag, verdict ORDER BY tag, verdict" 2>&1
