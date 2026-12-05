L=/opt/testharness/runs/hyp8-bootprobe-quant-t1/output/run-hyp8.log
grep -c "^\[smt-quant\]" $L; grep "^\[smt-quant\]" $L | awk '{print $2}' | sort | uniq -c | tr '\n' ' '; echo
echo "--- non-SM events after cyc 100k ---"; grep "^\[smt-quant\]" $L | grep -v " SM " | awk -F'cyc=' '{split($2,a," "); if (a[1]>100000) print}' | head -14 | cut -c1-200
echo "--- SM tail ---"; grep "^\[smt-quant\] SM" $L | tail -70 | awk 'NR%6==0' | cut -c1-215
echo "--- cycprog c0 from 215k ---"; grep -E "^\[cycprog\].*gen_core\[0\]" $L | sed -E "s/.*(cyc=)/\1/" | paste - - | awk -F'[= ]' '$2>=215000' | head -20
grep -E "smt-drain\] FINAL|TERMINATED|SUCCESS|FAILED|hang\] cyc" $L | sed -E "s/^.*fw_payload.elf //" | cut -c1-330 | head -8
