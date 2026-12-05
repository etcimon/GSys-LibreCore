#!/bin/bash
echo "=== BOOT WITNESS 2M ==="
tail -25 /opt/testharness/runs/hyp8-bootprobe-pipefix-2m/output/run-hyp8.log 2>/dev/null | grep -vE "^\s*$" | tail -18
echo "=== BRFIX branchy ==="
cat /opt/testharness/runs/mc-pipefix-brfix-t1/output/mc_branchy.verdict 2>/dev/null || tail -15 /opt/testharness/runs/mc-pipefix-brfix-t1/output/mc_branchy.log 2>/dev/null
echo "=== SMPFIX smode ==="
cat /opt/testharness/runs/mc-pipefix-smpfix-t1/output/mc_smode_parallel.verdict 2>/dev/null | head -3
