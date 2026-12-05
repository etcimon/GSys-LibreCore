python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite mc-lrscfix-amo-t1 mc-smtt0fix-smt-t1 mc-smtt0fix-wall-t1 mc-smtt0fix-wall-t2 hyp8-bootprobe-smtt0fix-t1 2>&1 | grep -E "^\s+[+=]" | cut -c1-170
L=/opt/testharness/runs/hyp8-bootprobe-smtt0fix-t1/output/run-hyp8.log
grep -E "^\[cycprog\]" $L | sed -E "s/.*(cyc=)/\1/" | awk '{print $1,$2,$3}' | paste - - | tail -3
