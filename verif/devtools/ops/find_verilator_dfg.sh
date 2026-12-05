base=/opt/testharness/runs/hyp8-integ-poshead-camref2/output
for x in __VdfgTmp_h0859b0a0__0 __VdfgTmp_h124400f1__0; do
 echo ===$x
 grep -R -n "$x" $base/model $base/obj_dir $base 2>/dev/null | head -30
 done
