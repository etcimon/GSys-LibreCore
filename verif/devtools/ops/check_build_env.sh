echo cmdbuild; cat /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic/output/command-build.json 2>/dev/null
echo env; tr '\0' '\n' < /proc/1250070/environ 2>/dev/null | grep -E 'HYP8_(STORAMIC|BUILD_TARGET|BUILD_PGO)' || true
echo defs; grep -a -- '-DG6LC_STORAMIC' /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic/output/model/Variane_testharness.mk /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic/output/model/*.d 2>/dev/null | head -10 || true
