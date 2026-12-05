#!/bin/bash
L=/opt/testharness/runs/mc-pipefix-brfix-t1/output/mc_branchy.log
echo "=== cycprog samples (retirement trend) ==="
grep -E "cycprog|cyc=" "$L" | grep -oE "cyc=[0-9]+ .*retired=[0-9]+|retired=[0-9]+" | tail -20
echo "=== last cycprog per core/hart ==="
grep "cycprog" "$L" | tail -12
echo "=== hang count / last hang ==="
grep -c "\[hang\]" "$L"; grep "\[hang\] FE:" "$L" | tail -3
echo "=== stall census latest ==="
grep "stall-census\|mem:" "$L" | tail -8
