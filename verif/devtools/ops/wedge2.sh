#!/bin/bash
L=/opt/testharness/runs/mc-pipefix-cov-t1/output/mc_branchy.log
echo "=== head 60 ==="; head -60 $L
echo "=== hang_dump samples ==="; grep -n "hang_dump\|HANG\|FE:" $L | head -20
echo "=== all final census lines (ret/empty) ==="
grep "stall-census] final" $L | sed -E 's/.*gen_core\[([0-9])\].*hart=([0-9]) ret=([0-9]+).*empty=([0-9]+).*/core\1 hart\2 ret=\3 empty=\4/'
echo "=== smt-drain FINAL ==="; grep "smt-drain] FINAL" $L
echo "=== verdict lines ==="; grep -nE "mc_verdict|mc_gap|SUCCESS|tohost|progExit" $L | head -20
