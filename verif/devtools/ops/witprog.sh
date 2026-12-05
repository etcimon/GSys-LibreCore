#!/bin/bash
L=/opt/testharness/runs/hyp8-bootprobe-pipefix-2m/output/run-hyp8.log
echo "=== boot hart latest ==="
grep "cycprog.*core\[0\].*hart=0" "$L" | tail -3
echo "=== max cycle reached ==="
grep -oE "cyc=[0-9]+" "$L" | sort -t= -k2 -n | tail -1
echo "=== witness still running? ==="
ps -o pid,etime,%cpu -p 9955 2>/dev/null | tail -1
