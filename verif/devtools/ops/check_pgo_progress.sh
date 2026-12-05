tail -8 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/pgo-train/train1.log 2>/dev/null || true
grep '\[preload\]' /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/pgo-train/train1.log 2>/dev/null | tail -3 || true
ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/pgo/*.gcda 2>/dev/null | wc -l || true
ps -o pid,etime,pcpu,rss,stat,comm -p 1374659 2>/dev/null || true
free -g | head -2
for p in 216539 1033944 1342810; do ps -o pid,comm,rss,pcpu -p $p 2>/dev/null | tail -1; done
