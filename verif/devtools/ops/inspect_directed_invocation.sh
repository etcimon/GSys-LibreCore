for T in hyp8-storamic-ckpt-boot-t1 hyp8-storamic-csrfix-boot-t1; do
 echo ==$T
 ls /opt/testharness/runs/$T/scripts 2>/dev/null || true
 cat /opt/testharness/runs/$T/run.env 2>/dev/null | head -80 || true
 cat /opt/testharness/runs/$T/output/run_hyp8_storamic_ckpt.log 2>/dev/null || true
 cat /opt/testharness/runs/$T/output/storamic-ckpt-results.json 2>/dev/null | head -80 || true
done
