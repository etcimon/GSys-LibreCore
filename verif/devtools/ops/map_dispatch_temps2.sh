base=/opt/testharness/runs/hyp8-integ-poshead-camref2/output/model
for sym in __VdfgTmp_h0859b0a0__0 __VdfgTmp_h124400f1__0; do
 echo ===$sym
 for f in $(grep -RslI "$sym" "$base" 2>/dev/null | grep -E '\.(cpp|h)$' | head -4); do echo FILE=$f; grep -n -C4 "$sym" "$f" | head -100; done
done
