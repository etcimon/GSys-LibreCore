#!/usr/bin/env bash
# Sequential full-arm A/B: prev then improved (no CPU contention).
set -uo pipefail
LIST=/mnt/e/cva6/.devin-tmp/sessions.txt
bash /mnt/e/cva6/.devin-tmp/arm_measure.sh prev     "$LIST"
bash /mnt/e/cva6/.devin-tmp/arm_measure.sh improved "$LIST"
echo "=== BOTH ARMS DONE ==="
