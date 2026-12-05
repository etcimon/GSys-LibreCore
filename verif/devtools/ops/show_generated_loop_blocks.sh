cd /opt/testharness/runs/hyp8-integ-poshead-camref2/output/model 2>/dev/null || exit 0
echo ===ldhead assign
sed -n '3975,4005p' Vg6lc_testharness_g6lc_core__pi28__DepSet_h1ff964a8__3.cpp
echo ===stvalid block
sed -n '880,945p' Vg6lc_testharness_g6lc_core__pi28__DepSet_h30577657__59.cpp
echo ===flush ctrl output
sed -n '5628,5665p' Vg6lc_testharness_g6lc_core__pi28__DepSet_h30577657__36.cpp
echo ===controller comb block before
sed -n '5560,5638p' Vg6lc_testharness_g6lc_core__pi28__DepSet_h30577657__36.cpp
