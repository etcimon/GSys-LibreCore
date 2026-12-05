echo procs
ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt4' | grep -v grep | head -10 || true
echo harness
tail -35 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/build-harness.log 2>/dev/null || echo no-build-log-yet
echo results
cat /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/results.json 2>/dev/null | python3 -c 'import sys,json; x=json.load(sys.stdin); print(x.get("status"),x.get("build",{}).get("rc"),x.get("build",{}).get("modelSha256"))' 2>/dev/null || true
echo lints
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/lint-*.log 2>/dev/null || true
