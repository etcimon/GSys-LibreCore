L=/opt/testharness/runs/mc-lrscfix-amo-t1/output/mc_za64rs_independence.log
ls -la $L | cut -c20-; grep -c "^\[hang\] cyc=" $L; grep -n "^\[hang\] cyc=" $L | head -2 | cut -c1-80
grep -vE "^\[(rob|boot|hang)\]" $L | cut -c1-200 | tail -6
awk '/^\[hang\] cyc=/{n++} n==1 && /^\[hang\]/' $L | grep -E "SB head|LU |ldport|LSU|lu_state" | sed -E 's/ at=TOP[^ ]*//' | cut -c1-330 | head -6
echo "--- coverage-t2 reference (smtquantfix model) ---"
R=/opt/testharness/runs/mc-coverage-t2/output/mc_za64rs_independence.log
grep -E "SUCCESS|FAILED|mc_verdict" $R | sed -E 's/^.*elf //' | cut -c1-160 | head -4
