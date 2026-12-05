L=/opt/testharness/runs/hyp8-bootprobe-smtt0fix-t1/output/run-hyp8.log
grep -E "^\[cycprog\]" $L | sed -E "s/.*(cyc=)/\1/" | awk '{print $1,$2,$3}' | paste - - | tail -6
grep -c "smt-quant" $L; grep "smt-quant\] DP" $L | tail -3 | cut -c1-200
grep -aE "OpenSBI|Platform|Boot HART|Linux" $L | head -5 | cut -c1-120
for t in mc-smtt0fix-smt-t1 mc-smtt0fix-wall-t1 mc-smtt0fix-wall-t2; do f=$(ls -t /opt/testharness/runs/$t/output/*.log | grep -v gcc | head -1); echo "$t: $(ls /opt/testharness/runs/$t/output/*.log | grep -vc gcc) logs, cur=$(basename $f) $(grep -E '^\[cycprog\]|SUCCESS|FAILED' $f | tail -1 | cut -c1-120)"; done
cat /mnt/null 2>/dev/null; ls /opt/testharness/runs/hyp8-casack-aggregate-t1/output 2>/dev/null | tr '\n' ' '
uptime
