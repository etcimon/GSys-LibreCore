grep -n -A5 -B5 -E 'no matches|unsupported packed|selected|transform|rule|plugin' /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt3/output/model/build.log 2>/dev/null | tail -160 || true
ls -la /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt3/output/model/hyp8-packed-tiled 2>/dev/null | head || true
cat /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt3/output/model/hyp8-packed-tiled/manifest.json 2>/dev/null | head -80 || true
