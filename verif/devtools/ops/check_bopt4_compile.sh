echo tuning_manifest
cat /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/hyp8-packed-tiled/manifest.json 2>/dev/null | python3 -c 'import sys,json; x=json.load(sys.stdin); print(x.get("summary"))' 2>/dev/null || echo no-manifest
echo processes
ps auxww | grep -E 'hyp8-integ-poshead-camref2-storamic-bopt4|Vg6lc_testharness' | grep -v grep | head -12 || true
echo buildtail
tail -20 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/model/build.log 2>/dev/null || true
echo harness
tail -8 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt4/output/build-harness.log 2>/dev/null || true
