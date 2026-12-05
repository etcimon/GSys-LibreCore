#!/bin/bash
L=/opt/testharness/runs/mc-pipefix-brfix-t1/output/mc_branchy.log
echo "=== census/smt lines ==="
grep -nE "census|smt|retire|hart" "$L" | grep -vE "^\[hang\]|l2-stall|rob\]" | tail -30
