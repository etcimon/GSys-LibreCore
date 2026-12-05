echo ===first
ps -eo pid,stat,etime,pcpu,args | grep 'hyp8-integ-poshead-camref2-stqloopfix' | grep -v grep | head -10
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix/output/results.json /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix/output/model/Variane_testharness 2>/dev/null || true
tail -12 /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix/output/build.log 2>/dev/null || true
echo ===load
uptime
free -g | head -2
