base=/opt/testharness/runs/hyp8-integ-poshead-camref2/output/model
for sym in __VdfgTmp_h0859b0a0__0 __VdfgTmp_h124400f1__0; do
 echo ===$sym
 grep -RsnI --include='*.cpp' --include='*.h' "${sym} *=" "$base" 2>/dev/null | head -30
 grep -RsnI --include='*.cpp' --include='*.h' "${sym} =" "$base" 2>/dev/null | head -30
done
