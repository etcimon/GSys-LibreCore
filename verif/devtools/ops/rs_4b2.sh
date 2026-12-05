L=/opt/testharness/runs/hyp8-bootprobe-casack2-t1/output/run-hyp8.log
grep -E "^\[cycprog\].*gen_core\[0\]" $L | sed -E "s/.*(cyc=)/\1/" | awk '{print $1,$2,$3}' | paste - - | tail -40
grep -c "smt-quant" $L
