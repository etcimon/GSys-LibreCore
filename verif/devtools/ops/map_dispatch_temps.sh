base=/opt/testharness/runs/hyp8-integ-poshead-camref2/output/model
for sym in __VdfgTmp_h0859b0a0__0 __VdfgTmp_h124400f1__0; do
 echo ===$sym
 grep -Rsl "$sym" "$base" 2>/dev/null | head -5
 f=$(grep -Rsl "$sym" "$base" 2>/dev/null | head -1)
 if [ -n "$f" ]; then grep -n -C4 "$sym" "$f" | head -100; fi
done
