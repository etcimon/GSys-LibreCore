d=/opt/testharness/runs/mc-lrscfix-caslock-t1
python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite mc-lrscfix-caslock-t1 2>&1 | tail -2
cat $d/output/mc-directed-results.json 2>/dev/null | head -30
grep -E "mc_verdict|retired|held" $d/output/mc_cas_lock_handoff.log | tail -6 | cut -c1-250
