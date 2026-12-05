T=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/model/pgo-train/train1.log
echo SIZE; ls -lh "$T" 2>/dev/null || true
echo KEY
grep -E '\[preload\] ckpt|STORAMIC_CKPT_STATE|\[boot\]|OpenSBI|cyc ' "$T" 2>/dev/null | head -30 || true
echo TAIL
tail -30 "$T" 2>/dev/null || true
echo PROC
ps -p 1280255 -o pid,etime,pcpu,stat,cmd 2>/dev/null || true
