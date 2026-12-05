grep -Rahm6 'STORAMIC_CKPT_STATE\|\[preload\] ckpt' /opt/testharness/runs/hyp8-storamic-*/*/output 2>/dev/null | head -40 || true
grep -Rahm6 'STORAMIC_CKPT_STATE\|\[preload\] ckpt' /opt/testharness/runs/hyp8-storamic-* 2>/dev/null | head -40 || true
