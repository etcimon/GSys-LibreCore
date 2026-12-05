for f in /opt/testharness/runs/hyp8-integ-poshead-camref2/output/model/build.log /opt/testharness/runs/hyp8-integ-poshead-camref2/output/lint-scalar.log /opt/testharness/runs/hyp8-integ-poshead-camref2/output/lint-smt2.log; do
 echo ===$f
 grep -a -n -A18 -B3 -E 'UNOPTFLAT.*(flush_ctrl|st_valid|ld_head_checked|ooo_dispatch)|flush_ctrl.*UNOPTFLAT|st_valid.*UNOPTFLAT|ld_head_checked.*UNOPTFLAT' "$f" 2>/dev/null | head -160
done
