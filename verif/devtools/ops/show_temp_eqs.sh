base=/opt/testharness/runs/hyp8-integ-poshead-camref2/output/model
for spec in '17 1 75' '80 2840 2895' '7 1110 1165' '3 5315 5350'; do set -- $spec; echo ===file$1-lines$2-$3; sed -n "$2,${3}p" "$base/Vg6lc_testharness_g6lc_core__pi28__DepSet_h30577657__${1}.cpp"; done
