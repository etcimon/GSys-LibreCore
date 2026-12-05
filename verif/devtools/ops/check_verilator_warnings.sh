for b in hyp8-integ-poshead-camref2 hyp8-integ-poshead-camref2-stqloopfix hyp8-integ-poshead-camref2-stqloopfix2; do
 echo ===$b
 for f in /opt/testharness/runs/$b/output/build.log /opt/testharness/runs/$b/output/*.log; do [ -f "$f" ] || continue; echo --$(basename "$f"); grep -a -E 'UNOPTFLAT|CIRCULAR|Active region|Warning-' "$f" | head -30; done
done
