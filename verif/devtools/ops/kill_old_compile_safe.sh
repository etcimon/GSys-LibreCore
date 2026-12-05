base='/opt/testharness/runs/hyp8-integ-poshead-camref2'
pat="${base}-storamic/output"
pkill -9 -f "$pat" 2>/dev/null || true
sleep 1
echo old-count=$(pgrep -f "$pat" 2>/dev/null | wc -l)
echo corrected-count=$(pgrep -f "${base}-storamic-bopt/output" 2>/dev/null | wc -l)
