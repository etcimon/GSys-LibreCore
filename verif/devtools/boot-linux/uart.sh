#!/bin/bash
L=/opt/testharness/runs/hyp8-bootprobe-pipefix-2m/output/run-hyp8.log
echo "=== UART/console lines ==="
grep -aiE "uart|console|\[ *[0-9]+\.[0-9]+\]|OpenSBI|Linux version|boot hart|random:|Starting" "$L" | head -40
echo "=== log size/tail markers ==="
wc -l "$L"; tail -3 "$L"
echo "=== distinct boot-hart pcs (last 200 cycprog core0 hart0) ==="
grep "cycprog.*core\[0\].*hart=0" "$L" | tail -200 | grep -oE "last_pc=[0-9a-f]+" | sort | uniq -c | sort -rn | head -15
