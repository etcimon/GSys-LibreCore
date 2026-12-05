#!/bin/bash
L=/opt/testharness/runs/mc-pipefix-coh-t1/output/mc_smode_parallel.log
echo "=== cycprog lines (retirement over time) ==="
grep -nE "cycprog|ret=" $L | head -40
echo "=== head 50 ==="
head -50 $L
echo "=== grep sfence/amo/tlb activity ==="
grep -icE "sfence|tlb|ptw|shoot" $L
