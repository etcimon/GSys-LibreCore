L=/opt/testharness/runs/hyp8-bootprobe-quant-t1/output/run-hyp8.log
ls -la $L; grep -c "^\[smt-quant\]" $L
echo "--- kinds ---"; grep "^\[smt-quant\]" $L | awk '{print $2}' | sort | uniq -c
echo "--- first POL/other events ---"; grep "^\[smt-quant\]" $L | grep -v " SM " | head -12 | cut -c1-330
echo "--- SM around switch + later ---"; grep "^\[smt-quant\] SM" $L | awk 'NR<=6 || NR%12==0' | cut -c1-330 | tail -28
echo "--- cycprog c0 tail ---"; grep -E "^\[cycprog\].*gen_core\[0\]" $L | sed -E "s/.*(cyc=)/\1/" | paste - - | tail -3
echo "--- build ---"; tail -2 /opt/testharness/runs/hyp8-lrscfix-aggregate-t1/output/build-hyp8.log 2>/dev/null | cut -c1-160; ls /opt/testharness/runs/hyp8-lrscfix-aggregate-t1/output/ 2>/dev/null | head
