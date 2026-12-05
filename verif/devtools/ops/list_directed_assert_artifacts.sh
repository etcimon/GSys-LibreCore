D=/opt/testharness/runs/hyp8-storamic-ckpt-boot-t1/output
ls -lh "$D" | head -50
echo LOGTAIL; tail -80 "$D/run-boot.log" 2>/dev/null || ls "$D"/*.log 2>/dev/null | head
