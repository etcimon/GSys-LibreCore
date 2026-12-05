for d in hyp8-integ-poshead-camref2-storamic-bopt2 hyp8-integ-poshead-camref2-storamic-bopt; do echo ===$d; ls -lt --time-style=long-iso /opt/testharness/runs/$d/output/model/pgo/*.gcda 2>/dev/null | head -2; ls -lt --time-style=long-iso /opt/testharness/runs/$d/output/model/pgo/*.gcda 2>/dev/null | tail -2; stat -c '%y binary' /opt/testharness/runs/$d/output/model/Variane_testharness 2>/dev/null; done
echo bopt4current
stat -c '%y trainlog' /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/pgo-train/train1.log
ps -o pid,etime,pcpu,stat,comm -p 1374659 2>/dev/null || echo done
