f=/opt/testharness/runs/hyp8-integ-poshead-camref2/output/model/Vg6lc_testharness_g6lc_core__pi28__DepSet_h30577657__26__Slow.cpp
sed -n '2950,3050p' "$f"
echo ===uses-othercpp
base=/opt/testharness/runs/hyp8-integ-poshead-camref2/output/model
for sym in __VdfgTmp_h0859b0a0__0 __VdfgTmp_h124400f1__0; do
 echo ---$sym
 grep -RsnI --include='Vg6lc_testharness_g6lc_core*.cpp' "$sym" "$base" 2>/dev/null | grep -v trigrprev | head -30
done
