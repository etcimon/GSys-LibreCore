L=/opt/testharness/runs/hyp8-bootprobe-quant-t1/output/run-hyp8.log
grep "^\[smt-quant\]" $L | awk '{print $2}' | sort | uniq -c | tr '\n' ' '; echo
echo "--- non-SM events after cyc 100k (first 10, last 4) ---"; grep "^\[smt-quant\]" $L | grep -v " SM " | awk -F'cyc=' '{split($2,a," "); if (a[1]>100000) print}' > /tmp/q_ev.txt; wc -l < /tmp/q_ev.txt; head -10 /tmp/q_ev.txt | cut -c1-200; tail -4 /tmp/q_ev.txt | cut -c1-200
echo "--- SM from 221k ---"; grep "^\[smt-quant\] SM" $L | awk -F'cyc=' '{split($2,a," "); if (a[1]>=221000) print}' | awk 'NR<=8 || NR%10==0' | cut -c1-215 | head -22
echo "--- cycprog c0 from 220k ---"; grep -E "^\[cycprog\].*gen_core\[0\]" $L | sed -E "s/.*(cyc=)/\1/" | paste - - | awk -F'[= ]' '$2>=220000' | head -20
grep -E "smt-drain\] FINAL|TERMINATED|SUCCESS|FAILED|hang\] cyc" $L | sed -E "s/^.*fw_payload.elf //" | cut -c1-360 | head -8
