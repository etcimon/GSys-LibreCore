for f in /opt/testharness/runs/hyp8-storamic-ckpt-mh-t1/output/mh-oracle-peer-b.log /opt/testharness/runs/hyp8-storamic-ckpt-mh-t1/output/mh-dual-active.log /opt/testharness/runs/hyp8-storamic-ckpt-mh-t1/output/summary.txt /opt/testharness/runs/hyp8-storamic-ckpt-mh-t1/output/run_hyp8_storamic_ckpt.log; do
 echo ==$f
 tail -120 "$f" 2>/dev/null || true
done
