echo ===local-runner-log
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix/output 2>/dev/null | head || echo no-output-yet
cat /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix/output/results.json 2>/dev/null || true
echo ===buildlog
tail -30 /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix/output/build-harness.log 2>/dev/null || true
echo ===procs
ps -eo pid,stat,pcpu,etime,args | grep -E 'hyp8-integ-poshead-camref2-stqloopfix|run_hyp8_integration.py' | grep -v grep | head -12
