kill -TERM 1302240 2>/dev/null || true
sleep 2
ps -p 1302240 -o pid,stat,cmd 2>/dev/null || echo flow-model-stopped
tail -8 /opt/testharness/runs/hyp8-storamic-scalar-bopt-flow/output/run_hyp8_storamic_ckpt.log 2>/dev/null || true
