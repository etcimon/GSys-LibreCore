cd /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/model 2>/dev/null || exit 0
sed -n '1,90p' Vg6lc_testharness.mk
printf '\nclasses top\n'
sed -n '1,45p' Vg6lc_testharness_classes.mk
printf '\ndep file\n'
cat hyp8_tb.d 2>/dev/null | head -20
