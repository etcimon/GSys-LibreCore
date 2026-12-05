#!/bin/bash
L=/opt/testharness/runs/mc-pipefix-brfix-t1/output/mc_branchy.log
echo "=== fe-hold-stuck / special markers ==="
grep -nE "fe-hold-stuck|reseed|redirect|epoch|flush" "$L" | head -20
echo "=== first hang dump context (what preceded wedge) ==="
grep -n "\[hang\]" "$L" | head -3
n=$(grep -n "\[hang\]" "$L" | head -1 | cut -d: -f1); sed -n "$((n-30)),$((n))p" "$L" | grep -vE "^\[hang\] (IQ|LSU|CSR|LU|D|I)" | head -30
