date -u +%FT%TZ
ps -o pid,etime,pcpu,stat,comm -p 1374659 2>/dev/null || echo training-done
echo gcda $(ls /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/pgo/*.gcda 2>/dev/null | wc -l)
tail -4 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/build-harness.log 2>/dev/null
echo compileprocs $(ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt4.*/(cc1plus|g\+\+|make)' | grep -v grep | wc -l)
echo abstate $(cat /opt/testharness/runs/hyp8-storamic-ab-bopt4/output/state.txt 2>/dev/null)
